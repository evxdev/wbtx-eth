// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXProofVerifier } from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";

/// @notice Always-accepts verifier used ONLY so the handler can exercise both
///         proof-mode call paths (mint accounting / registry state machine /
///         redeem lifecycle) at fuzzer speed. Digest/signature/merkle
///         soundness is exercised with REAL crypto in
///         EthereumWBTXEVXVerifierTest and EthereumWBTXAdversarialPack; this
///         suite is about the higher-level accounting/state-machine
///         properties (ETH-WBTX-R14), not proof verification itself.
contract ExtendedInvariantVerifier is IEthereumWBTXProofVerifier {
    bytes32 public immutable trustClass;

    constructor(bytes32 trustClass_) {
        trustClass = trustClass_;
    }

    function verifyMint(bytes32, bytes calldata) external pure returns (bool) {
        return true;
    }

    function verifyRedeemFulfillment(bytes32, bytes calldata) external pure returns (bool) {
        return true;
    }

    function proofTrustClass() external view returns (bytes32) {
        return trustClass;
    }
}

contract EthereumWBTXExtendedInvariantHandler is Test {
    EthereumWBTX public immutable token;
    EthereumWBTXBridge public immutable bridge;
    BTXOutpointRegistry public immutable registry;
    address public immutable user;

    uint256 public nextMint;
    uint256[] public redeemIds;
    mapping(uint256 => bool) public redeemObservedFulfilled;
    mapping(uint256 => bool) public redeemObservedRefunded;

    bytes32[] public consumedMintKeys;
    mapping(bytes32 => bool) private _mintKeyTracked;

    bytes32[] public consumedPayoutKeys;
    mapping(bytes32 => bool) private _payoutKeyTracked;

    constructor(EthereumWBTX token_, EthereumWBTXBridge bridge_, BTXOutpointRegistry registry_, address user_) {
        token = token_;
        bridge = bridge_;
        registry = registry_;
        user = user_;
    }

    function mintCommittee(uint64 amountSeed) external {
        uint64 amountSat = uint64(bound(amountSeed, 1, 100));
        EthereumWBTXBridge.MintParams memory p = EthereumWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(abi.encode("ext-invariant-mint-committee", nextMint++)),
            sourceVout: 0,
            to: user,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });
        try bridge.mint(p, "proof") {
            _trackConsumedMintKey(registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode));
        } catch { }
    }

    /// @notice Second mint lane via EVX_LC so accounting/state-machine
    ///         invariants cover both proof modes, not just COMMITTEE_V1.
    function mintEvxLc(uint64 amountSeed) external {
        uint64 amountSat = uint64(bound(amountSeed, 1, 100));
        EthereumWBTXBridge.MintParams memory p = EthereumWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(abi.encode("ext-invariant-mint-evxlc", nextMint++)),
            sourceVout: 0,
            to: user,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_EVX_LC()
        });
        try bridge.mint(p, "proof") {
            _trackConsumedMintKey(registry.mintKey(p.sourceChainId, p.sourceTxid, p.sourceVout, p.proofMode));
        } catch { }
    }

    function requestRedeem(uint64 amountSeed) external {
        uint256 balance = token.balanceOf(user);
        if (balance < bridge.SAT_SCALE()) return;
        uint256 maxSat = balance / bridge.SAT_SCALE();
        uint256 amountSat = bound(amountSeed, 1, maxSat);
        uint256 amountWbtx = amountSat * bridge.SAT_SCALE();
        vm.startPrank(user);
        token.approve(address(bridge), amountWbtx);
        // Valid BTX P2MR (witness v2) destination: OP_2 (0x52) PUSH32 (0x20) +
        // 32-byte nonzero merkle root, per-call unique, so requestRedeem's PQ
        // destination validation (ETH-WBTX-R5) accepts it and the redeem path
        // is exercised.
        bytes memory dest = abi.encodePacked(hex"5220", bytes32(uint256(redeemIds.length + 1)));
        try bridge.requestRedeem(amountWbtx, dest) returns (uint256 redeemId) {
            redeemIds.push(redeemId);
        } catch { }
        vm.stopPrank();
    }

    function fulfillRedeem(uint256 seed) external {
        if (redeemIds.length == 0) return;
        uint256 redeemId = redeemIds[seed % redeemIds.length];
        bytes32 payoutTxid = keccak256(abi.encode("ext-invariant-payout", redeemId));
        bytes32 payoutKey = registry.payoutKey(bridge.btxChainId(), payoutTxid, 0);
        try bridge.fulfillRedeem(
            redeemId, payoutTxid, 0, uint64(block.timestamp + 1 days), bridge.PROOF_MODE_COMMITTEE(), "proof"
        ) {
            redeemObservedFulfilled[redeemId] = true;
            _trackConsumedPayoutKey(payoutKey);
        } catch { }
    }

    function refundRedeem(uint256 seed) external {
        if (redeemIds.length == 0) return;
        uint256 redeemId = redeemIds[seed % redeemIds.length];
        // Push time far enough that the refund timeout (7 days, set in setUp)
        // is reachable; harmless no-op for redeems that are already closed or
        // not yet requested at this seed.
        vm.warp(block.timestamp + 8 days);
        try bridge.refundRedeem(redeemId) {
            redeemObservedRefunded[redeemId] = true;
        } catch { }
    }

    function warp(uint256 seed) external {
        vm.warp(block.timestamp + bound(seed, 0, 2 days));
    }

    function consumedMintKeysLength() external view returns (uint256) {
        return consumedMintKeys.length;
    }

    function consumedPayoutKeysLength() external view returns (uint256) {
        return consumedPayoutKeys.length;
    }

    function redeemIdsLength() external view returns (uint256) {
        return redeemIds.length;
    }

    function _trackConsumedMintKey(bytes32 key) private {
        if (!_mintKeyTracked[key]) {
            _mintKeyTracked[key] = true;
            consumedMintKeys.push(key);
        }
    }

    function _trackConsumedPayoutKey(bytes32 key) private {
        if (!_payoutKeyTracked[key]) {
            _payoutKeyTracked[key] = true;
            consumedPayoutKeys.push(key);
        }
    }
}

/// @title EthereumWBTXExtendedInvariants
/// @notice ETH-WBTX-R14 extended invariant targets, additive to
///         EthereumWBTXInvariants.t.sol:
///         - INV-1 escrow conservation
///         - INV-2 supply+queued+pending never exceeds reported backing (both lanes)
///         - INV-3 registry terminality (None/Reserved -> Consumed, never back)
///         - INV-4 payout single-consume (Consumed stays Consumed)
///         - INV-5 redeem terminality (fulfilled/refunded is a permanent, exclusive state)
contract EthereumWBTXExtendedInvariants is StdInvariant, Test {
    EthereumWBTX internal token;
    ManualReserveGate internal reserve;
    BTXOutpointRegistry internal registry;
    EthereumWBTXBridge internal bridge;
    EthereumWBTXExtendedInvariantHandler internal handler;

    address internal admin = address(0xA11CE);
    address internal user = address(0xB0B);

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 30 days);
        ExtendedInvariantVerifier committeeVerifier = new ExtendedInvariantVerifier(keccak256("COMMITTEE"));
        ExtendedInvariantVerifier evxLcVerifier = new ExtendedInvariantVerifier(keccak256("EVX_VALIDATOR_LC"));
        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), committeeVerifier, reserve, registry, 1, 1001, admin, 0
        );

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(1_000_000 ether);
        bridge.setLimits(0, 1 days, 0, 0, 7 days);
        // Enable the EVX_LC lane too with its own trust-class-correct verifier,
        // preserving constructor/setVerifier class-pinning while covering both
        // accounting paths.
        bridge.setVerifier(bridge.PROOF_MODE_EVX_LC(), evxLcVerifier);
        vm.stopPrank();

        handler = new EthereumWBTXExtendedInvariantHandler(token, bridge, registry, user);
        targetContract(address(handler));
    }

    /// @dev INV-1: the bridge's own wBTX balance is EXACTLY the escrow backing
    ///      outstanding redeem requests — never more (leaked/rescued) or less
    ///      (under-collateralized redeems).
    function invariant_escrowConservation() public view {
        assertEq(token.balanceOf(address(bridge)), bridge.pendingRedeemWbtx());
    }

    /// @dev INV-2: minted + queued + pending liabilities never exceed reported
    ///      backing, across BOTH proof-mode mint lanes.
    function invariant_supplyQueuedPendingNeverExceedsBacking() public view {
        assertLe(
            token.totalSupply() + bridge.queuedMintWbtx() + bridge.pendingRedeemWbtx(), reserve.availableBackingWbtx()
        );
    }

    /// @dev INV-3: every mint source key the handler has observed consumed
    ///      stays Consumed forever (None -> Reserved -> Consumed or
    ///      None -> Consumed, never a way back out of Consumed).
    function invariant_registryMintTerminality() public view {
        uint256 n = handler.consumedMintKeysLength();
        for (uint256 i = 0; i < n; i++) {
            bytes32 key = handler.consumedMintKeys(i);
            assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
        }
    }

    /// @dev INV-4: every payout object the handler has observed claimed stays
    ///      Consumed forever — a payout can never be claimed twice.
    function invariant_payoutSingleConsume() public view {
        uint256 n = handler.consumedPayoutKeysLength();
        for (uint256 i = 0; i < n; i++) {
            bytes32 key = handler.consumedPayoutKeys(i);
            assertEq(uint8(registry.state(key)), uint8(BTXOutpointRegistry.SourceState.Consumed));
        }
    }

    /// @dev INV-5: once a redeem is observed fulfilled (or refunded) it can
    ///      never later show refunded (or fulfilled) — the two outcomes are
    ///      permanent and mutually exclusive.
    function invariant_redeemTerminality() public view {
        uint256 n = handler.redeemIdsLength();
        for (uint256 i = 0; i < n; i++) {
            uint256 redeemId = handler.redeemIds(i);
            (,,,,,, bool fulfilled, bool refunded) = bridge.redeems(redeemId);
            if (handler.redeemObservedFulfilled(redeemId)) {
                assertTrue(fulfilled);
                assertFalse(refunded);
            }
            if (handler.redeemObservedRefunded(redeemId)) {
                assertTrue(refunded);
                assertFalse(fulfilled);
            }
        }
    }
}
