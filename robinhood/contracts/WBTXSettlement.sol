// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IWBTXSettlement } from "./interfaces/IWBTXSettlement.sol";

/// @title WBTXSettlement
/// @notice Companion Robinhood Chain settlement contract beside `RobinhoodWBTXBridge` (kept OUT of the
///         bridge itself per SETTLEMENT-CONTRACT-SPEC.md §3/§16 and
///         docs/specs/wbtx-robinhood-lite-settlement/ARCHITECTURE.md). Lets a wBTX "maker" create
///         conditional settlement agreements releasing wBTX for ETH/allowlisted-ERC20
///         counter-assets. v1 supports TWO funding modes: upfront-funded and EIP-2612-permit.
/// @dev BTX-origin funding is DEFERRED to v2. A permissionless "credit an inbound bridge mint to
///      my Created agreement by amount-matching against the unassigned pool" path is a genuine
///      fund-theft surface (threat-model S-14 / violates P0-10): an attacker creates their OWN
///      same-amount agreement (maker/wbtxRecipient = attacker) and front-runs the credit call,
///      attributing a victim's minted wBTX to the attacker's agreement, then drains it. The
///      `openWbtxLiabilities <= balanceOf(this)` invariant holds throughout the theft, so it
///      cannot be caught by accounting alone — attribution must be cryptographically bound.
///      v2 requires either a CREATE2-per-agreement address that IS the mint target (the shared
///      contract never auto- or manually-attributes an inbound mint) or a deposit-leaf that binds
///      `agreementId`, so a mint can never be mis-attributed. Until then, this contract has NO
///      BTX-origin entrypoint at all and the `Created` status is unreachable.
/// @dev Security posture mirrors the sibling bridge contracts: AccessControlDefaultAdminRules +
///      EIP712 + ReentrancyGuard + SafeERC20, strict CEI (status flipped / liabilities adjusted
///      BEFORE any external call), balance-delta accounting on every inbound ERC20 pull (rejects
///      fee-on-transfer by construction), and a terminal `AgreementStatus` that is NEVER deleted
///      (it is the replay guard for the deterministic `agreementId`).
///      Spec corrections vs. SETTLEMENT-CONTRACT-SPEC.md/THREAT-MODEL-PREIMPL.md applied:
///      (1) `counterparty` is stored; (2) `createAgreement` is non-payable; (3) wBTX is pulled
///      via `safeTransferFrom` + delta, not a raw transfer; (6) `fillWithPermit` is EIP-2612 only,
///      pulling wBTX FIRST so a bad allowance/permit reverts before any counter-asset moves;
///      (7) terminal agreement state is never deleted. (Corrections 4/5 are aggregator/reserve
///      concerns not in this contract; correction 8's BTX-origin amount-binding is REJECTED for
///      v1 as unsafe — see the deferral note above.)
contract WBTXSettlement is EIP712("WBTXSettlement", "1"), AccessControlDefaultAdminRules, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Constants / roles
    // ---------------------------------------------------------------------

    uint256 public constant SAT_SCALE = 1e10;

    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant RESCUER_ROLE = keccak256("RESCUER_ROLE");

    bytes32 public constant AGREEMENT_TYPEHASH = keccak256(
        "AgreementTerms(address maker,address wbtxRecipient,address counterparty,address counterAsset,address counterAssetRecipient,uint256 wbtxAmount,uint256 counterAmount,uint64 expiry,uint64 salt,bytes32 metadataHash)"
    );

    // ---------------------------------------------------------------------
    // Immutables
    // ---------------------------------------------------------------------

    IERC20 public immutable wbtx;
    address public immutable bridge;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @dev Packed into 6 slots: {maker,status,expiry} | wbtxRecipient | counterparty |
    ///      counterAsset | counterAssetRecipient | {wbtxAmount,counterAmount}.
    struct AgreementState {
        address maker;
        IWBTXSettlement.AgreementStatus status;
        uint64 expiry;
        address wbtxRecipient;
        address counterparty;
        address counterAsset;
        address counterAssetRecipient;
        uint128 wbtxAmount;
        uint128 counterAmount;
    }

    mapping(bytes32 => AgreementState) public agreements;
    mapping(address => bool) public counterAssetAllowed;

    /// @notice Sum of `wbtxAmount` for every agreement currently in Funded status. Invariant:
    ///         `openWbtxLiabilities <= wbtx.balanceOf(address(this))` at all times.
    uint256 public openWbtxLiabilities;

    bool public createsPaused;
    bool public fillsPaused;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event AgreementCreated(
        bytes32 indexed agreementId,
        address indexed maker,
        address wbtxRecipient,
        address indexed counterparty,
        address counterAsset,
        address counterAssetRecipient,
        uint256 wbtxAmount,
        uint256 counterAmount,
        uint64 expiry,
        uint64 salt,
        bytes32 metadataHash
    );
    event AgreementFunded(bytes32 indexed agreementId);
    event AgreementFilled(bytes32 indexed agreementId, address indexed filler);
    event AgreementCancelled(bytes32 indexed agreementId, address indexed by);
    event AgreementRefunded(bytes32 indexed agreementId, address indexed to, uint256 wbtxAmount);
    event CounterAssetAllowlisted(address indexed asset);
    event UnassignedSwept(address indexed to, uint256 amount);
    event ForeignRescued(address indexed token, address indexed to, uint256 amount);
    event CreatesPausedSet(bool paused, address indexed by);
    event FillsPausedSet(bool paused, address indexed by);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error BadAmount();
    error AmountOverflow();
    error NotSatoshiAligned();
    error ExpiryInPast();
    error CounterAssetNotAllowed();
    error AgreementExists();
    error UnknownAgreement();
    error AgreementClosed();
    error Expired();
    error NotYetExpired();
    error NotMaker();
    error NotCounterparty();
    error WrongCounterAmount();
    error WrongEthValue();
    error UnexpectedEth();
    error EthTransferFailed();
    error FeeOnTransferDetected();
    error BadSignature();
    error InsufficientUnassignedBalance();
    error CreatesPaused();
    error FillsPaused();
    error CannotRescueWbtx();

    modifier whenCreatesNotPaused() {
        if (createsPaused) revert CreatesPaused();
        _;
    }

    modifier whenFillsNotPaused() {
        if (fillsPaused) revert FillsPaused();
        _;
    }

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(IERC20 wbtx_, address bridge_, address admin, uint48 adminDelay)
        AccessControlDefaultAdminRules(adminDelay, admin)
    {
        if (address(wbtx_) == address(0) || bridge_ == address(0) || admin == address(0)) revert ZeroAddress();
        wbtx = wbtx_;
        bridge = bridge_;
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    /// @notice Allowlist `asset` as a supported ERC20 counter-asset. Forward-only by
    ///         construction — there is no un-allowlist function, so a funded agreement's
    ///         `counterAsset` can never be "re-interpreted" out from under it (P0-9).
    function allowCounterAsset(address asset) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (asset == address(0)) revert ZeroAddress();
        counterAssetAllowed[asset] = true;
        emit CounterAssetAllowlisted(asset);
    }

    function setCreatesPaused(bool paused) external onlyRole(PAUSER_ROLE) {
        createsPaused = paused;
        emit CreatesPausedSet(paused, msg.sender);
    }

    function setFillsPaused(bool paused) external onlyRole(PAUSER_ROLE) {
        fillsPaused = paused;
        emit FillsPausedSet(paused, msg.sender);
    }

    /// @notice Sweep wBTX that is NOT backing any Funded agreement (i.e. above
    ///         `openWbtxLiabilities`) to the RESCUER sink — e.g. wBTX sent to this contract by a
    ///         direct transfer outside any agreement flow. Can NEVER touch escrowed liabilities:
    ///         the amount is bounded by `unassigned = balanceOf(this) - openWbtxLiabilities`, and
    ///         since every Funded agreement's `wbtxAmount` is counted in `openWbtxLiabilities`
    ///         (asserted by `_checkLiabilityInvariant` after every mutation and by the invariant
    ///         suite's `openLiabilitiesExactlyMatchesFundedSet`), the sweepable pool is exactly
    ///         the stray/unattributed surplus and nothing more. This bound is unchanged by the
    ///         removal of BTX-origin mode — there is simply no on-chain path that turns stray
    ///         wBTX into agreement escrow, so all surplus is sweepable stray funds.
    function sweepUnassigned(address to, uint256 amount) external onlyRole(RESCUER_ROLE) nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 unassigned = wbtx.balanceOf(address(this)) - openWbtxLiabilities;
        if (amount > unassigned) revert InsufficientUnassignedBalance();
        wbtx.safeTransfer(to, amount);
        emit UnassignedSwept(to, amount);
    }

    /// @notice Rescue any non-wBTX ERC20 sent to this contract by mistake.
    function rescueForeign(IERC20 token, address to, uint256 amount) external onlyRole(RESCUER_ROLE) nonReentrant {
        if (address(token) == address(wbtx)) revert CannotRescueWbtx();
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit ForeignRescued(address(token), to, amount);
    }

    // ---------------------------------------------------------------------
    // Mode 1: upfront-funded
    // ---------------------------------------------------------------------

    /// @notice Maker creates and immediately funds an agreement. Non-payable (correction #2 —
    ///         upfront funding is wBTX, not ETH); wBTX is pulled via `safeTransferFrom` +
    ///         balance-delta (correction #3), rejecting fee-on-transfer by construction.
    function createAgreement(IWBTXSettlement.AgreementTerms calldata terms)
        external
        nonReentrant
        whenCreatesNotPaused
        returns (bytes32 agreementId)
    {
        if (msg.sender != terms.maker) revert NotMaker();
        agreementId = _validateTermsAndComputeId(terms);
        if (agreements[agreementId].status != IWBTXSettlement.AgreementStatus.None) revert AgreementExists();

        uint256 before = wbtx.balanceOf(address(this));
        wbtx.safeTransferFrom(terms.maker, address(this), terms.wbtxAmount);
        uint256 delta = wbtx.balanceOf(address(this)) - before;
        if (delta != terms.wbtxAmount) revert FeeOnTransferDetected();

        _store(agreementId, terms, IWBTXSettlement.AgreementStatus.Funded);
        openWbtxLiabilities += terms.wbtxAmount;
        _checkLiabilityInvariant();

        _emitCreated(agreementId, terms);
        emit AgreementFunded(agreementId);
    }

    /// @notice Fill a Funded (upfront-funded) agreement by paying the exact counter-asset.
    ///         `counterAmount` is a caller-supplied confirmation value that must match the
    ///         stored terms (fat-finger / stale-quote guard), not an independent price input.
    function fillAgreement(bytes32 agreementId, uint256 counterAmount)
        external
        payable
        nonReentrant
        whenFillsNotPaused
    {
        AgreementState storage a = agreements[agreementId];
        _requireFundedAndFillable(a);
        if (a.counterparty != address(0) && msg.sender != a.counterparty) revert NotCounterparty();
        if (counterAmount != a.counterAmount) revert WrongCounterAmount();

        address wbtxRecipient = a.wbtxRecipient;
        address counterAsset = a.counterAsset;
        address counterAssetRecipient = a.counterAssetRecipient;
        uint256 wbtxAmount = a.wbtxAmount;
        uint256 settleCounterAmount = a.counterAmount;

        // CEI: flip state + release liability BEFORE any external call.
        a.status = IWBTXSettlement.AgreementStatus.Filled;
        openWbtxLiabilities -= wbtxAmount;
        _checkLiabilityInvariant();

        _settleCounterAsset(counterAsset, settleCounterAmount, counterAssetRecipient);
        wbtx.safeTransfer(wbtxRecipient, wbtxAmount);

        emit AgreementFilled(agreementId, msg.sender);
    }

    /// @notice Maker withdraws their own unfilled (Funded) agreement before expiry. Never
    ///         pause-gated (mirrors refund's unblockable posture for the maker's own funds).
    ///         In v1 every live agreement is Funded (the `Created` status is unreachable), so
    ///         this is simply "the maker reclaims escrow of a not-yet-filled agreement."
    function cancelAgreement(bytes32 agreementId) external nonReentrant {
        AgreementState storage a = agreements[agreementId];
        IWBTXSettlement.AgreementStatus status = a.status;
        if (status == IWBTXSettlement.AgreementStatus.None) revert UnknownAgreement();
        if (status != IWBTXSettlement.AgreementStatus.Funded) revert AgreementClosed();
        if (msg.sender != a.maker) revert NotMaker();

        address maker = a.maker;
        uint256 wbtxAmount = a.wbtxAmount;

        a.status = IWBTXSettlement.AgreementStatus.Cancelled;
        openWbtxLiabilities -= wbtxAmount;
        _checkLiabilityInvariant();

        emit AgreementCancelled(agreementId, msg.sender);
        wbtx.safeTransfer(maker, wbtxAmount);
    }

    /// @notice Refund a Funded agreement after expiry. NEVER pause-gated and unblockable by any
    ///         admin role (P0-8) — this is the single most important liveness guarantee in the
    ///         contract: a maker whose upfront-funded agreement was never filled can always
    ///         reclaim their wBTX once expiry passes, regardless of pause state or admin action.
    function refundAgreement(bytes32 agreementId) external nonReentrant {
        AgreementState storage a = agreements[agreementId];
        _requireFunded(a);
        // Refund maturity is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < a.expiry) revert NotYetExpired();

        address maker = a.maker;
        uint256 wbtxAmount = a.wbtxAmount;

        a.status = IWBTXSettlement.AgreementStatus.Refunded;
        openWbtxLiabilities -= wbtxAmount;
        _checkLiabilityInvariant();

        wbtx.safeTransfer(maker, wbtxAmount);
        emit AgreementRefunded(agreementId, maker, wbtxAmount);
    }

    // ---------------------------------------------------------------------
    // Mode 2: permit-based (atomic, no pre-fill storage)
    // ---------------------------------------------------------------------

    /// @notice Atomically create-and-fill an agreement from a maker's EIP-712 agreement
    ///         signature + an EIP-2612 permit authorizing the wBTX pull. wBTX is pulled FIRST
    ///         (permit tolerated via try/catch so a benign front-run of the permit call cannot
    ///         DoS a legitimate fill — `safeTransferFrom` is the real gate) so that ANY failure
    ///         to obtain wBTX reverts the whole transaction before the counter-asset is ever
    ///         touched (correction #6 / P0-6). The terminal Filled state is written for THIS
    ///         `agreementId` before external calls (CEI) and is the replay guard — the identical
    ///         terms (same salt) can never be filled twice.
    function fillWithPermit(
        IWBTXSettlement.AgreementTerms calldata terms,
        bytes calldata makerSignature,
        uint256 counterAmount,
        uint256 permitDeadline,
        uint8 permitV,
        bytes32 permitR,
        bytes32 permitS
    ) external payable nonReentrant whenFillsNotPaused returns (bytes32 agreementId) {
        // `_validateTermsAndComputeId` already enforces `terms.expiry > block.timestamp`
        // (ExpiryInPast otherwise) — fillWithPermit collapses create+fill into one atomic call,
        // so that create-time check IS this path's expiry/fill-window check; there is no
        // separate later point at which `terms.expiry` could still be checked against a newer
        // `block.timestamp`.
        agreementId = _validateTermsAndComputeId(terms);
        if (agreements[agreementId].status != IWBTXSettlement.AgreementStatus.None) revert AgreementExists();
        if (terms.counterparty != address(0) && msg.sender != terms.counterparty) revert NotCounterparty();
        if (counterAmount != terms.counterAmount) revert WrongCounterAmount();

        bytes32 digest = _hashTypedDataV4(_hashTerms(terms));
        if (ECDSA.recover(digest, makerSignature) != terms.maker) revert BadSignature();

        // CEI: terminal state written before any external call.
        _store(agreementId, terms, IWBTXSettlement.AgreementStatus.Filled);

        // Pull wBTX FIRST. Tolerate a permit call that reverts (e.g. a benign front-run that
        // already consumed the nonce with the same owner/spender/value) — `safeTransferFrom`
        // below is the actual authorization gate and will revert if the allowance ends up
        // insufficient for any reason, atomically reverting the whole fill before the
        // counter-asset is ever pulled from the taker.
        // slither-disable-next-line unchecked-lowlevel
        try IERC20Permit(address(wbtx))
            .permit(terms.maker, address(this), terms.wbtxAmount, permitDeadline, permitV, permitR, permitS) { }
            catch { }

        uint256 wbtxBefore = wbtx.balanceOf(address(this));
        wbtx.safeTransferFrom(terms.maker, address(this), terms.wbtxAmount);
        uint256 wbtxDelta = wbtx.balanceOf(address(this)) - wbtxBefore;
        if (wbtxDelta != terms.wbtxAmount) revert FeeOnTransferDetected();

        _settleCounterAsset(terms.counterAsset, terms.counterAmount, terms.counterAssetRecipient);
        wbtx.safeTransfer(terms.wbtxRecipient, terms.wbtxAmount);

        _emitCreated(agreementId, terms);
        emit AgreementFilled(agreementId, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Mode 3: BTX-origin — DEFERRED to v2 (see the contract-header deferral note).
    // Intentionally NO entrypoint: any create-then-credit-by-amount path is a fund-theft
    // surface (threat-model S-14 / P0-10). A v2 needs CREATE2-per-agreement (the mint target
    // IS the agreement) or an agreementId-bound deposit leaf so a mint can never be
    // mis-attributed. `sweepUnassigned` still lets RESCUER recover genuinely-stray wBTX.
    // ---------------------------------------------------------------------

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function agreementTermsHash(IWBTXSettlement.AgreementTerms calldata terms) external pure returns (bytes32) {
        return _hashTerms(terms);
    }

    function agreementDigest(IWBTXSettlement.AgreementTerms calldata terms) external view returns (bytes32) {
        return _hashTypedDataV4(_hashTerms(terms));
    }

    function computeAgreementId(IWBTXSettlement.AgreementTerms calldata terms) external view returns (bytes32) {
        return _computeId(terms);
    }

    // ---------------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------------

    function _hashTerms(IWBTXSettlement.AgreementTerms calldata terms) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                AGREEMENT_TYPEHASH,
                terms.maker,
                terms.wbtxRecipient,
                terms.counterparty,
                terms.counterAsset,
                terms.counterAssetRecipient,
                terms.wbtxAmount,
                terms.counterAmount,
                terms.expiry,
                terms.salt,
                terms.metadataHash
            )
        );
    }

    function _computeId(IWBTXSettlement.AgreementTerms calldata terms) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                block.chainid,
                address(this),
                terms.maker,
                terms.wbtxRecipient,
                terms.counterparty,
                terms.counterAsset,
                terms.counterAssetRecipient,
                terms.wbtxAmount,
                terms.counterAmount,
                terms.expiry,
                terms.salt,
                terms.metadataHash
            )
        );
    }

    function _validateTermsAndComputeId(IWBTXSettlement.AgreementTerms calldata terms)
        private
        view
        returns (bytes32 agreementId)
    {
        if (terms.maker == address(0) || terms.wbtxRecipient == address(0) || terms.counterAssetRecipient == address(0))
        {
            revert ZeroAddress();
        }
        if (terms.wbtxAmount == 0 || terms.counterAmount == 0) revert BadAmount();
        if (terms.wbtxAmount > type(uint128).max || terms.counterAmount > type(uint128).max) revert AmountOverflow();
        if (terms.wbtxAmount % SAT_SCALE != 0) revert NotSatoshiAligned();
        // Creation-time expiry sanity is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (terms.expiry <= block.timestamp) revert ExpiryInPast();
        if (terms.counterAsset != address(0) && !counterAssetAllowed[terms.counterAsset]) {
            revert CounterAssetNotAllowed();
        }

        agreementId = _computeId(terms);
    }

    function _store(bytes32 id, IWBTXSettlement.AgreementTerms calldata terms, IWBTXSettlement.AgreementStatus status)
        private
    {
        agreements[id] = AgreementState({
            maker: terms.maker,
            status: status,
            expiry: terms.expiry,
            wbtxRecipient: terms.wbtxRecipient,
            counterparty: terms.counterparty,
            counterAsset: terms.counterAsset,
            counterAssetRecipient: terms.counterAssetRecipient,
            // Safe: bounds already checked in `_validateTermsAndComputeId`.
            // forge-lint: disable-next-line(unsafe-typecast)
            wbtxAmount: uint128(terms.wbtxAmount),
            // forge-lint: disable-next-line(unsafe-typecast)
            counterAmount: uint128(terms.counterAmount)
        });
    }

    function _emitCreated(bytes32 agreementId, IWBTXSettlement.AgreementTerms calldata terms) private {
        emit AgreementCreated(
            agreementId,
            terms.maker,
            terms.wbtxRecipient,
            terms.counterparty,
            terms.counterAsset,
            terms.counterAssetRecipient,
            terms.wbtxAmount,
            terms.counterAmount,
            terms.expiry,
            terms.salt,
            terms.metadataHash
        );
    }

    /// @dev Shared "may this Funded agreement be filled right now" guard for `fillAgreement`.
    function _requireFundedAndFillable(AgreementState storage a) private view {
        _requireFunded(a);
        // Fill-window expiry is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > a.expiry) revert Expired();
    }

    /// @dev Distinguishes None (UnknownAgreement) / a terminal state (AgreementClosed) from the
    ///      only fillable/refundable status, Funded. (The `Created` status is unreachable in v1 —
    ///      BTX-origin funding is deferred to v2 — so it needs no branch here.)
    function _requireFunded(AgreementState storage a) private view {
        IWBTXSettlement.AgreementStatus status = a.status;
        if (status == IWBTXSettlement.AgreementStatus.None) revert UnknownAgreement();
        if (status != IWBTXSettlement.AgreementStatus.Funded) revert AgreementClosed();
    }

    /// @notice ETH counter-asset uses `msg.value` (checked exact, no over/underpay); ERC20
    ///         counter-asset is pulled to this contract first with a balance-delta check
    ///         (rejects fee-on-transfer) and then pushed to `recipient` — never routed through
    ///         `balanceOf(this)`-driven agreement logic, purely a pull/verify/push primitive.
    function _settleCounterAsset(address counterAsset, uint256 counterAmount, address recipient) private {
        if (counterAsset == address(0)) {
            if (msg.value != counterAmount) revert WrongEthValue();
            (bool ok,) = recipient.call{ value: counterAmount }("");
            if (!ok) revert EthTransferFailed();
        } else {
            if (msg.value != 0) revert UnexpectedEth();
            IERC20 asset = IERC20(counterAsset);
            uint256 before = asset.balanceOf(address(this));
            asset.safeTransferFrom(msg.sender, address(this), counterAmount);
            uint256 delta = asset.balanceOf(address(this)) - before;
            if (delta != counterAmount) revert FeeOnTransferDetected();
            asset.safeTransfer(recipient, counterAmount);
        }
    }

    /// @dev Defense-in-depth runtime assertion of the HARD invariant
    ///      `openWbtxLiabilities <= wbtx.balanceOf(address(this))`, re-checked after every
    ///      mutation of either quantity (create/fill/cancel/refund). A violation here is
    ///      a Panic (should-never-happen), not a user-facing rejection.
    function _checkLiabilityInvariant() private view {
        assert(openWbtxLiabilities <= wbtx.balanceOf(address(this)));
    }
}
