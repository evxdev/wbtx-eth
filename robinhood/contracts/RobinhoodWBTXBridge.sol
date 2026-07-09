// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { BTXOutpointRegistry } from "./BTXOutpointRegistry.sol";
import { BTXP2MRDestinationLib } from "./BTXP2MRDestinationLib.sol";
import { IRobinhoodWBTX } from "./interfaces/IRobinhoodWBTX.sol";
import { IRobinhoodWBTXProofVerifier } from "./interfaces/IRobinhoodWBTXProofVerifier.sol";
import { IReserveGate } from "./interfaces/IReserveGate.sol";

/// @title RobinhoodWBTXBridge
/// @notice ERC-20 mint/redeem bridge for Robinhood Chain WBTX. Unlike EVX native
///         WBTXBridge, this contract performs the ERC-20 money movement itself.
/// @dev Also satisfies IRobinhoodWBTXBridgeReader (the minimal read surface proof
///      verifiers use); `MintParams` here and in that interface are declared as
///      distinct Solidity types but MUST stay ABI-layout-identical.
contract RobinhoodWBTXBridge is EIP712, AccessControlDefaultAdminRules, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant SAT_SCALE = 1e10;

    bytes32 public constant GOVERNANCE_ROLE = keccak256("GOVERNANCE_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant FULFILLER_ROLE = keccak256("FULFILLER_ROLE");

    bytes32 public constant PROOF_MODE_COMMITTEE = keccak256("COMMITTEE_V1");
    bytes32 public constant PROOF_MODE_EVX_LC = keccak256("EVX_LC_V1");

    /// @notice RH-WBTX-R7: required verifier trust classes per proof mode. A
    ///         verifier being set/staged into a mode must report a matching
    ///         `proofTrustClass()`, so a wrong or wrongly-typed contract cannot
    ///         be selected for a mode it was never designed to secure.
    bytes32 public constant VERIFIER_CLASS_COMMITTEE = keccak256("COMMITTEE");
    bytes32 public constant VERIFIER_CLASS_EVX_LC = keccak256("EVX_VALIDATOR_LC");

    bytes32 private constant MINT_TYPEHASH = keccak256(
        "MintAuthorization(uint64 sourceChainId,bytes32 sourceTxid,uint32 sourceVout,address to,uint64 amountSat,uint64 expiry,uint256 destinationChainId,uint256 bridgeId,address token,address verifier,bytes32 proofMode)"
    );
    bytes32 private constant REDEEM_FULFILLMENT_TYPEHASH = keccak256(
        "RedeemFulfillment(uint256 redeemId,address requester,uint256 amountWbtx,uint64 amountSat,bytes32 destinationHash,bytes32 payoutTxid,uint32 payoutVout,uint64 expiry,uint64 sourceChainId,uint256 destinationChainId,uint256 bridgeId,address token,address verifier)"
    );

    IRobinhoodWBTX public immutable token;
    BTXOutpointRegistry public immutable outpointRegistry;
    uint256 public immutable bridgeId;
    uint64 public immutable btxChainId;

    /// @notice Per-mode proof verifier registry. Replaces a single `verifier`
    ///         slot so COMMITTEE_V1 (phase 1) and EVX_LC_V1 (phase 2, EVX
    ///         validator-set light client) can be enabled/rotated independently.
    ///         At least one mode is always enabled (see `setVerifier`).
    mapping(bytes32 => IRobinhoodWBTXProofVerifier) public verifiers;
    IReserveGate public reserveGate;

    /// @notice Delay (seconds) staged verifier/reserve-gate rotations must wait
    ///         between `stageVerifierRotation`/`stageReserveGateRotation` and
    ///         `executeStagedRotation`. Zero (the constructor default) executes
    ///         immediately, matching today's dev/testnet behavior; production
    ///         deployments set this nonzero via `setRotationDelay`.
    uint64 public rotationDelay;

    /// @notice A governance-initiated, timelock-delayed, guardian-vetoable
    ///         rotation of either a per-mode proof verifier (kind 1) or the
    ///         reserve gate (kind 2). Alongside — not replacing — the immediate
    ///         `setVerifier`/`setReserveGate` paths kept for dev/testnet.
    struct StagedRotation {
        uint8 kind;
        bytes32 proofMode;
        address target;
        uint64 executeAfter;
        bool exists;
        bool vetoed;
    }

    mapping(uint256 => StagedRotation) public stagedRotations;
    uint256 public rotationNonce;

    bool public mintPaused;
    bool public redeemPaused;

    uint256 public queuedMintWbtx;
    uint64 public windowMintCapSat;
    uint64 public windowDuration;
    uint64 public windowStart;
    uint64 public windowMintedSat;

    uint64 public optimisticThresholdSat;
    uint64 public guardianDelay;
    uint64 public redeemRefundTimeout;

    /// @notice RH-WBTX-R5/R11: minimum satoshi amount a redeem request may
    ///         specify. Below this, the on-chain escrow/fulfillment/refund
    ///         bookkeeping cost can exceed the redeemed value itself (a dust
    ///         request), so it is rejected outright rather than accepted and
    ///         left uneconomical to fulfill or refund. Defaults to 1 (the
    ///         satoshi-scale floor already enforced by `requestRedeem`'s
    ///         `amountWbtx % SAT_SCALE == 0` check), so this is a no-op unless
    ///         governance raises it. Initialized to 1 in the constructor.
    uint64 public minRedeemSat;

    uint256 public pendingRedeemWbtx;
    uint256 public redeemNonce;

    struct MintParams {
        uint64 sourceChainId;
        bytes32 sourceTxid;
        uint32 sourceVout;
        address to;
        uint64 amountSat;
        uint64 expiry;
        uint256 destinationChainId;
        bytes32 proofMode;
    }

    struct QueuedMint {
        MintParams params;
        uint64 executeAfter;
        bool exists;
    }

    struct Redeem {
        address from;
        uint256 amountWbtx;
        uint64 amountSat;
        bytes32 destinationHash;
        uint64 requestedAt;
        uint64 refundAfter;
        bool fulfilled;
        bool refunded;
    }

    mapping(bytes32 => QueuedMint) public queuedMints;
    mapping(uint256 => Redeem) public redeems;

    event MintExecuted(
        bytes32 indexed sourceKey,
        bytes32 sourceTxid,
        uint32 sourceVout,
        address indexed to,
        uint64 amountSat,
        uint256 amountWbtx
    );
    event MintQueued(bytes32 indexed sourceKey, address indexed to, uint64 amountSat, uint64 executeAfter);
    event MintCancelled(bytes32 indexed sourceKey, address indexed by);
    event RedeemRequested(
        uint256 indexed redeemId, address indexed from, uint64 amountSat, bytes btxDestination, uint256 amountWbtx
    );
    event RedeemFulfilled(uint256 indexed redeemId, bytes32 btxTxid, uint32 vout);
    event RedeemRefunded(uint256 indexed redeemId, address indexed to, uint256 amountWbtx);
    event VerifierUpdated(bytes32 indexed proofMode, address indexed verifier);
    event ReserveGateUpdated(address indexed reserveGate);
    event RotationDelayUpdated(uint64 delay);
    event RotationStaged(uint256 indexed id, uint8 kind, bytes32 proofMode, address target, uint64 executeAfter);
    event RotationVetoed(uint256 indexed id, address indexed by);
    event VerifierRotated(bytes32 indexed proofMode, address indexed oldVerifier, address indexed newVerifier);
    event ReserveGateRotated(address indexed oldReserveGate, address indexed newReserveGate);
    event MintPausedSet(bool paused, address indexed by);
    event RedeemPausedSet(bool paused, address indexed by);
    event LimitsUpdated(
        uint64 windowMintCapSat,
        uint64 windowDuration,
        uint64 optimisticThresholdSat,
        uint64 guardianDelay,
        uint64 redeemRefundTimeout
    );
    event MinRedeemSatUpdated(uint64 minRedeemSat);

    error ZeroAddress();
    error MintPaused();
    error RedeemPaused();
    error BadDestination();
    error BadAmount();
    error AmountOverflow();
    error WrongSourceChain();
    error WrongDestinationChain();
    error BadProofMode();
    error ExpiredProof();
    error BadProof();
    error ReserveGateUnhealthy();
    error WindowCapExceeded();
    error AlreadyQueued();
    error NotQueued();
    error TooEarly();
    error QueueWouldExpire();
    error QueuedMintsOutstanding();
    error PendingRedeemsOutstanding();
    error BadRefundTimeout();
    error UnknownRedeem();
    error RedeemClosed();
    error RefundTooEarly();
    error NotStaged();
    error RotationAlreadyVetoed();
    error WrongVerifierClass();
    error RefundWindowOpen();
    error DustAmount();
    error InvalidMinRedeemSat();

    modifier whenMintNotPaused() {
        if (mintPaused) revert MintPaused();
        _;
    }

    modifier whenRedeemNotPaused() {
        if (redeemPaused) revert RedeemPaused();
        _;
    }

    constructor(
        IRobinhoodWBTX token_,
        IRobinhoodWBTXProofVerifier verifier_,
        IReserveGate reserveGate_,
        BTXOutpointRegistry outpointRegistry_,
        uint256 bridgeId_,
        uint64 btxChainId_,
        address admin,
        uint48 adminDelay
    ) EIP712("RobinhoodWBTXBridge", "1") AccessControlDefaultAdminRules(adminDelay, admin) {
        if (
            address(token_) == address(0) || address(verifier_) == address(0) || address(reserveGate_) == address(0)
                || address(outpointRegistry_) == address(0) || admin == address(0)
        ) revert ZeroAddress();
        _assertVerifierClass(PROOF_MODE_COMMITTEE, address(verifier_));
        token = token_;
        verifiers[PROOF_MODE_COMMITTEE] = verifier_;
        reserveGate = reserveGate_;
        outpointRegistry = outpointRegistry_;
        bridgeId = bridgeId_;
        btxChainId = btxChainId_;
        windowDuration = 1 days;
        redeemRefundTimeout = 7 days;
        minRedeemSat = 1;
        _grantRole(GOVERNANCE_ROLE, admin);
    }

    /// @notice Enable, rotate, or disable the verifier for `proofMode`. Rotation
    ///         guards are conservative: ANY change to ANY mode is blocked while a
    ///         mint is queued or a redeem is pending, not just changes to the mode
    ///         being touched.
    function setVerifier(bytes32 proofMode, IRobinhoodWBTXProofVerifier verifier_) external onlyRole(GOVERNANCE_ROLE) {
        if (!_isKnownProofMode(proofMode)) revert BadProofMode();
        if (queuedMintWbtx != 0) revert QueuedMintsOutstanding();
        if (pendingRedeemWbtx != 0) revert PendingRedeemsOutstanding();
        if (address(verifier_) == address(0)) {
            // address(0) disables a mode. At least one mode must always remain
            // enabled, so disabling is only allowed while the OTHER mode is set.
            bytes32 otherMode = proofMode == PROOF_MODE_COMMITTEE ? PROOF_MODE_EVX_LC : PROOF_MODE_COMMITTEE;
            if (address(verifiers[otherMode]) == address(0)) revert ZeroAddress();
        } else {
            _assertVerifierClass(proofMode, address(verifier_));
        }
        address oldVerifier = address(verifiers[proofMode]);
        verifiers[proofMode] = verifier_;
        emit VerifierUpdated(proofMode, address(verifier_));
        emit VerifierRotated(proofMode, oldVerifier, address(verifier_));
    }

    function setReserveGate(IReserveGate reserveGate_) external onlyRole(GOVERNANCE_ROLE) {
        if (address(reserveGate_) == address(0)) revert ZeroAddress();
        address oldReserveGate = address(reserveGate);
        reserveGate = reserveGate_;
        emit ReserveGateUpdated(address(reserveGate_));
        emit ReserveGateRotated(oldReserveGate, address(reserveGate_));
    }

    /// @notice Set the timelock delay staged rotations must wait before they
    ///         become executable. Zero (dev/testnet default) allows immediate
    ///         execution; production deployments should set this nonzero (see
    ///         `ValidateRobinhoodWBTXReadiness`).
    function setRotationDelay(uint64 delay) external onlyRole(GOVERNANCE_ROLE) {
        rotationDelay = delay;
        emit RotationDelayUpdated(delay);
    }

    /// @notice Stage a governance-initiated verifier rotation for `proofMode`,
    ///         executable after `rotationDelay` seconds unless vetoed by
    ///         GUARDIAN_ROLE. Alongside — not replacing — the immediate
    ///         `setVerifier` path.
    function stageVerifierRotation(bytes32 proofMode, IRobinhoodWBTXProofVerifier verifier_)
        external
        onlyRole(GOVERNANCE_ROLE)
        returns (uint256 id)
    {
        if (!_isKnownProofMode(proofMode)) revert BadProofMode();
        if (address(verifier_) == address(0)) {
            // address(0) disables a mode. At least one mode must always remain
            // enabled, so disabling is only allowed while the OTHER mode is set.
            bytes32 otherMode = proofMode == PROOF_MODE_COMMITTEE ? PROOF_MODE_EVX_LC : PROOF_MODE_COMMITTEE;
            if (address(verifiers[otherMode]) == address(0)) revert ZeroAddress();
        } else {
            _assertVerifierClass(proofMode, address(verifier_));
        }
        uint64 executeAfter = uint64(block.timestamp) + rotationDelay;
        id = ++rotationNonce;
        stagedRotations[id] = StagedRotation({
            kind: 1,
            proofMode: proofMode,
            target: address(verifier_),
            executeAfter: executeAfter,
            exists: true,
            vetoed: false
        });
        emit RotationStaged(id, 1, proofMode, address(verifier_), executeAfter);
    }

    /// @notice Stage a governance-initiated reserve gate rotation, executable
    ///         after `rotationDelay` seconds unless vetoed by GUARDIAN_ROLE.
    ///         Alongside — not replacing — the immediate `setReserveGate` path.
    function stageReserveGateRotation(IReserveGate reserveGate_)
        external
        onlyRole(GOVERNANCE_ROLE)
        returns (uint256 id)
    {
        if (address(reserveGate_) == address(0)) revert ZeroAddress();
        uint64 executeAfter = uint64(block.timestamp) + rotationDelay;
        id = ++rotationNonce;
        stagedRotations[id] = StagedRotation({
            kind: 2,
            proofMode: bytes32(0),
            target: address(reserveGate_),
            executeAfter: executeAfter,
            exists: true,
            vetoed: false
        });
        emit RotationStaged(id, 2, bytes32(0), address(reserveGate_), executeAfter);
    }

    /// @notice Guardian veto of a staged rotation. A vetoed rotation can never
    ///         execute.
    function vetoRotation(uint256 id) external onlyRole(GUARDIAN_ROLE) {
        StagedRotation storage rotation = stagedRotations[id];
        if (!rotation.exists) revert NotStaged();
        if (rotation.vetoed) revert RotationAlreadyVetoed();
        rotation.vetoed = true;
        emit RotationVetoed(id, msg.sender);
    }

    /// @notice Execute a staged rotation once `executeAfter` has elapsed and it
    ///         has not been vetoed. Verifier rotations (kind 1) reuse the SAME
    ///         queue/pending guards as the immediate `setVerifier` path; reserve
    ///         gate rotations (kind 2) have no such guard, matching the
    ///         immediate `setReserveGate` path.
    function executeStagedRotation(uint256 id) external onlyRole(GOVERNANCE_ROLE) {
        StagedRotation memory rotation = stagedRotations[id];
        if (!rotation.exists) revert NotStaged();
        if (rotation.vetoed) revert RotationAlreadyVetoed();
        // Staged rotation maturity is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < rotation.executeAfter) revert TooEarly();

        if (rotation.kind == 1) {
            if (queuedMintWbtx != 0) revert QueuedMintsOutstanding();
            if (pendingRedeemWbtx != 0) revert PendingRedeemsOutstanding();
            if (rotation.target == address(0)) {
                // Re-assert the at-least-one-mode invariant at execution time,
                // not just at staging time — the other mode may have been
                // disabled via the immediate path in between.
                bytes32 otherMode =
                    rotation.proofMode == PROOF_MODE_COMMITTEE ? PROOF_MODE_EVX_LC : PROOF_MODE_COMMITTEE;
                if (address(verifiers[otherMode]) == address(0)) revert ZeroAddress();
            }
            address oldVerifier = address(verifiers[rotation.proofMode]);
            verifiers[rotation.proofMode] = IRobinhoodWBTXProofVerifier(rotation.target);
            emit VerifierRotated(rotation.proofMode, oldVerifier, rotation.target);
        } else {
            address oldReserveGate = address(reserveGate);
            reserveGate = IReserveGate(rotation.target);
            emit ReserveGateRotated(oldReserveGate, rotation.target);
        }

        delete stagedRotations[id];
    }

    /// @notice Convenience view for monitors: the `executeAfter` timestamp of a
    ///         staged rotation (0 if it does not exist).
    function pendingRotationExecuteAfter(uint256 id) external view returns (uint64) {
        return stagedRotations[id].executeAfter;
    }

    function setLimits(
        uint64 windowMintCapSat_,
        uint64 windowDuration_,
        uint64 optimisticThresholdSat_,
        uint64 guardianDelay_,
        uint64 redeemRefundTimeout_
    ) external onlyRole(GOVERNANCE_ROLE) {
        if (redeemRefundTimeout_ == 0) revert BadRefundTimeout();
        if (pendingRedeemWbtx != 0 && redeemRefundTimeout_ < redeemRefundTimeout) {
            revert PendingRedeemsOutstanding();
        }
        windowMintCapSat = windowMintCapSat_;
        windowDuration = windowDuration_ == 0 ? 1 days : windowDuration_;
        optimisticThresholdSat = optimisticThresholdSat_;
        guardianDelay = guardianDelay_;
        redeemRefundTimeout = redeemRefundTimeout_;
        emit LimitsUpdated(windowMintCapSat, windowDuration, optimisticThresholdSat, guardianDelay, redeemRefundTimeout);
    }

    function setMintPaused(bool paused) external onlyRole(PAUSER_ROLE) {
        mintPaused = paused;
        emit MintPausedSet(paused, msg.sender);
    }

    function setRedeemPaused(bool paused) external onlyRole(PAUSER_ROLE) {
        redeemPaused = paused;
        emit RedeemPausedSet(paused, msg.sender);
    }

    /// @notice RH-WBTX-R5/R11: set the dust floor below which `requestRedeem`
    ///         rejects a redeem outright (see `minRedeemSat`).
    function setMinRedeemSat(uint64 v) external onlyRole(GOVERNANCE_ROLE) {
        if (v == 0) revert InvalidMinRedeemSat();
        minRedeemSat = v;
        emit MinRedeemSatUpdated(v);
    }

    function mintDigest(MintParams memory params) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    MINT_TYPEHASH,
                    params.sourceChainId,
                    params.sourceTxid,
                    params.sourceVout,
                    params.to,
                    params.amountSat,
                    params.expiry,
                    params.destinationChainId,
                    bridgeId,
                    address(token),
                    address(verifiers[params.proofMode]),
                    params.proofMode
                )
            )
        );
    }

    function redeemFulfillmentDigest(uint256 redeemId, bytes32 btxTxid, uint32 vout, uint64 expiry, bytes32 proofMode)
        public
        view
        returns (bytes32)
    {
        Redeem memory redeemRecord = redeems[redeemId];
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    REDEEM_FULFILLMENT_TYPEHASH,
                    redeemId,
                    redeemRecord.from,
                    redeemRecord.amountWbtx,
                    redeemRecord.amountSat,
                    redeemRecord.destinationHash,
                    btxTxid,
                    vout,
                    expiry,
                    btxChainId,
                    block.chainid,
                    bridgeId,
                    address(token),
                    address(verifiers[proofMode])
                )
            )
        );
    }

    function mint(MintParams calldata params, bytes calldata proof) external whenMintNotPaused nonReentrant {
        _validateMintParams(params);
        bytes32 digest = mintDigest(params);
        if (!verifiers[params.proofMode].verifyMint(digest, proof)) revert BadProof();

        bytes32 sourceKey =
            outpointRegistry.mintKey(params.sourceChainId, params.sourceTxid, params.sourceVout, params.proofMode);
        if (queuedMints[sourceKey].exists) revert AlreadyQueued();

        if (optimisticThresholdSat != 0 && params.amountSat > optimisticThresholdSat && guardianDelay != 0) {
            uint64 executeAfter = uint64(block.timestamp) + guardianDelay;
            if (params.expiry < executeAfter) revert QueueWouldExpire();
            uint256 amountWbtx = uint256(params.amountSat) * SAT_SCALE;
            if (!reserveGate.isHealthy(token.totalSupply(), queuedMintWbtx + amountWbtx, pendingRedeemWbtx)) {
                revert ReserveGateUnhealthy();
            }
            outpointRegistry.reserveMint(params.sourceChainId, params.sourceTxid, params.sourceVout, params.proofMode);
            queuedMintWbtx += amountWbtx;
            queuedMints[sourceKey] = QueuedMint({ params: params, executeAfter: executeAfter, exists: true });
            emit MintQueued(sourceKey, params.to, params.amountSat, executeAfter);
            return;
        }

        _executeMint(params, sourceKey);
    }

    function executeQueuedMint(uint64 sourceChainId, bytes32 sourceTxid, uint32 sourceVout, bytes32 proofMode)
        external
        whenMintNotPaused
        nonReentrant
    {
        // The queued entry itself proves proofMode was a known, enabled mode at
        // queue time (mint() validated it via _validateMintParams); rotation and
        // disabling of any mode are blocked while queuedMintWbtx != 0, so the
        // mode's verifier cannot have been disabled since queuing. Execution does
        // NOT re-verify the proof — it only re-checks expiry.
        if (proofMode != PROOF_MODE_COMMITTEE && proofMode != PROOF_MODE_EVX_LC) revert BadProofMode();
        bytes32 sourceKey = outpointRegistry.mintKey(sourceChainId, sourceTxid, sourceVout, proofMode);
        QueuedMint memory queued = queuedMints[sourceKey];
        if (!queued.exists) revert NotQueued();
        // Guardian queue maturity is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < queued.executeAfter) revert TooEarly();
        // Mint proof expiry is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > queued.params.expiry) revert ExpiredProof();
        delete queuedMints[sourceKey];
        queuedMintWbtx -= uint256(queued.params.amountSat) * SAT_SCALE;
        _executeMint(queued.params, sourceKey);
    }

    function cancelQueuedMint(uint64 sourceChainId, bytes32 sourceTxid, uint32 sourceVout, bytes32 proofMode)
        external
        onlyRole(GUARDIAN_ROLE)
    {
        if (proofMode != PROOF_MODE_COMMITTEE && proofMode != PROOF_MODE_EVX_LC) revert BadProofMode();
        bytes32 sourceKey = outpointRegistry.mintKey(sourceChainId, sourceTxid, sourceVout, proofMode);
        QueuedMint memory queued = queuedMints[sourceKey];
        if (!queued.exists) revert NotQueued();
        delete queuedMints[sourceKey];
        queuedMintWbtx -= uint256(queued.params.amountSat) * SAT_SCALE;
        outpointRegistry.releaseMint(sourceChainId, sourceTxid, sourceVout, proofMode);
        emit MintCancelled(sourceKey, msg.sender);
    }

    function requestRedeem(uint256 amountWbtx, bytes calldata btxDestination)
        external
        whenRedeemNotPaused
        nonReentrant
        returns (uint256 redeemId)
    {
        if (!BTXP2MRDestinationLib.validate(btxDestination)) revert BadDestination();
        if (amountWbtx < SAT_SCALE || amountWbtx % SAT_SCALE != 0) revert BadAmount();
        uint256 sat = amountWbtx / SAT_SCALE;
        if (sat > type(uint64).max) revert AmountOverflow();
        if (sat < minRedeemSat) revert DustAmount();
        uint256 refundAfter = block.timestamp + redeemRefundTimeout;
        if (refundAfter > type(uint64).max) revert AmountOverflow();

        IERC20(address(token)).safeTransferFrom(msg.sender, address(this), amountWbtx);
        pendingRedeemWbtx += amountWbtx;
        // Safe after the explicit `type(uint64).max` bound above.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 amountSat = uint64(sat);
        redeemId = ++redeemNonce;
        redeems[redeemId] = Redeem({
            from: msg.sender,
            amountWbtx: amountWbtx,
            amountSat: amountSat,
            destinationHash: sha256(btxDestination),
            requestedAt: uint64(block.timestamp),
            // Safe after the explicit `type(uint64).max` bound above.
            // forge-lint: disable-next-line(unsafe-typecast)
            refundAfter: uint64(refundAfter),
            fulfilled: false,
            refunded: false
        });
        emit RedeemRequested(redeemId, msg.sender, amountSat, btxDestination, amountWbtx);
    }

    function fulfillRedeem(
        uint256 redeemId,
        bytes32 btxTxid,
        uint32 vout,
        uint64 expiry,
        bytes32 proofMode,
        bytes calldata proof
    ) external nonReentrant {
        Redeem storage redeemRecord = redeems[redeemId];
        if (redeemRecord.from == address(0)) revert UnknownRedeem();
        if (redeemRecord.fulfilled || redeemRecord.refunded) revert RedeemClosed();
        // Once a redeem enters its refund window it must be resolved by refund
        // ONLY — otherwise an off-chain relayer's fulfillment and the user's
        // self-refund can race in the same window and double-pay the user (once
        // on Robinhood, once on BTX). Requiring fulfillment strictly before
        // refundAfter makes the two exit paths mutually exclusive.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= redeemRecord.refundAfter) revert RefundWindowOpen();
        // Fulfillment authorization expiry is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > expiry) revert ExpiredProof();
        IRobinhoodWBTXProofVerifier fulfillmentVerifier = verifiers[proofMode];
        if (address(fulfillmentVerifier) == address(0)) revert BadProofMode();
        if (!fulfillmentVerifier.verifyRedeemFulfillment(
                redeemFulfillmentDigest(redeemId, btxTxid, vout, expiry, proofMode), proof
            )) {
            revert BadProof();
        }
        outpointRegistry.claimPayout(btxChainId, btxTxid, vout);
        redeemRecord.fulfilled = true;
        pendingRedeemWbtx -= redeemRecord.amountWbtx;
        token.burn(address(this), redeemRecord.amountWbtx);
        emit RedeemFulfilled(redeemId, btxTxid, vout);
    }

    function refundRedeem(uint256 redeemId) external nonReentrant {
        Redeem storage redeemRecord = redeems[redeemId];
        if (redeemRecord.from == address(0)) revert UnknownRedeem();
        if (redeemRecord.fulfilled || redeemRecord.refunded) revert RedeemClosed();
        // Refund timeout is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < redeemRecord.refundAfter) revert RefundTooEarly();
        redeemRecord.refunded = true;
        pendingRedeemWbtx -= redeemRecord.amountWbtx;
        IERC20(address(token)).safeTransfer(redeemRecord.from, redeemRecord.amountWbtx);
        emit RedeemRefunded(redeemId, redeemRecord.from, redeemRecord.amountWbtx);
    }

    function _validateMintParams(MintParams memory params) private view {
        if (params.to == address(0)) revert BadDestination();
        if (params.amountSat == 0) revert BadAmount();
        if (params.sourceChainId != btxChainId) revert WrongSourceChain();
        if (params.destinationChainId != block.chainid) revert WrongDestinationChain();
        if (address(verifiers[params.proofMode]) == address(0)) revert BadProofMode();
        // Mint proof expiry is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > params.expiry) revert ExpiredProof();
    }

    function _isKnownProofMode(bytes32 proofMode) private pure returns (bool) {
        return proofMode == PROOF_MODE_COMMITTEE || proofMode == PROOF_MODE_EVX_LC;
    }

    /// @notice RH-WBTX-R7: the verifier trust class required for `proofMode`.
    ///         Only called with an already-known mode (COMMITTEE_V1 or
    ///         EVX_LC_V1); the ternary is exhaustive over that domain.
    function _requiredVerifierClass(bytes32 proofMode) private pure returns (bytes32) {
        return proofMode == PROOF_MODE_COMMITTEE ? VERIFIER_CLASS_COMMITTEE : VERIFIER_CLASS_EVX_LC;
    }

    /// @notice RH-WBTX-R7: assert that `v` reports the trust class required
    ///         for `proofMode` before it can be set/staged into that mode.
    function _assertVerifierClass(bytes32 proofMode, address v) private view {
        // An address with no code makes CALL succeed trivially with empty
        // returndata; try/catch does not reliably surface that, so check code first.
        if (v.code.length == 0) revert WrongVerifierClass();
        bytes32 required = _requiredVerifierClass(proofMode);
        try IRobinhoodWBTXProofVerifier(v).proofTrustClass() returns (bytes32 actual) {
            if (actual != required) revert WrongVerifierClass();
        } catch {
            revert WrongVerifierClass();
        }
    }

    function _executeMint(MintParams memory params, bytes32 sourceKey) private {
        outpointRegistry.consumeMint(params.sourceChainId, params.sourceTxid, params.sourceVout, params.proofMode);
        _checkAndConsumeWindow(params.amountSat);
        uint256 amountWbtx = uint256(params.amountSat) * SAT_SCALE;
        if (!reserveGate.isHealthy(token.totalSupply() + amountWbtx, queuedMintWbtx, pendingRedeemWbtx)) {
            revert ReserveGateUnhealthy();
        }
        token.mint(params.to, amountWbtx);
        emit MintExecuted(sourceKey, params.sourceTxid, params.sourceVout, params.to, params.amountSat, amountWbtx);
    }

    function _checkAndConsumeWindow(uint64 amountSat) private {
        if (windowMintCapSat == 0) return;
        uint64 nowTs = uint64(block.timestamp);
        if (nowTs >= windowStart + windowDuration) {
            windowStart = nowTs;
            windowMintedSat = 0;
        }
        if (uint256(windowMintedSat) + amountSat > windowMintCapSat) revert WindowCapExceeded();
        windowMintedSat += amountSat;
    }
}
