// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { IReserveGate } from "../interfaces/IReserveGate.sol";

/// @title QuorumReserveGate
/// @notice Production reserve gate for Robinhood Chain WBTX. Replaces single-reporter
///         `ManualReserveGate` with a multi-reporter quorum: each round requires
///         at least `quorum` independent reports that agree within
///         `deviationBps` of their median before the reserve figure is
///         finalized. Adds heartbeat (max staleness) and an independent
///         emergency halt signal on top of the same `IReserveGate` shape.
/// @dev Backing accounting: `isHealthy` treats `operationalBufferWbtx` as
///      reserved headroom for unresolved claims/ops float, so liabilities must
///      clear `postMintSupply + queuedMintWbtx + pendingRedeemWbtx +
///      operationalBufferWbtx <= availableBackingWbtx`. Protocol fees are
///      intentionally excluded from `availableBackingWbtx` by policy — fee
///      balances are not backing and must never be counted as reserve.
contract QuorumReserveGate is IReserveGate, AccessControlDefaultAdminRules {
    bytes32 public constant REPORTER_ROLE = keccak256("REPORTER_ROLE");
    bytes32 public constant HALTER_ROLE = keccak256("HALTER_ROLE");

    uint256 public constant MAX_REPORTS_PER_ROUND = 32;
    uint256 public constant BPS_DENOMINATOR = 10_000;

    struct RoundState {
        uint256[] values;
    }

    uint256 public quorum;
    uint16 public deviationBps;
    uint256 public operationalBufferWbtx;
    uint64 public maxStaleness;

    uint64 public lastFinalizedRound;
    bool public halted;

    /// @notice X-3 (wBTX two-product reserve reconciliation). Governance-pinned
    ///         to the EVX-side `WBTXCustodyCensus.custodyCommitment(ROBINHOOD_WRAPPER)`
    ///         value — the fold over every BTX script this Robinhood-wrapper
    ///         product has claimed custody of. `reportReserve` must supply the
    ///         EXACT current pin (else {WrongCustodyCommitment}), and
    ///         `isHealthy` is fail-closed (`false`) while this is `bytes32(0)`
    ///         (not yet pinned) — a reserve figure with no bound custody
    ///         commitment can never be treated as healthy backing, closing the
    ///         "point the wrapper at a native custody script, nothing reverts"
    ///         double-pledge gap.
    bytes32 public custodyCommitment;

    uint256 private _availableBackingWbtx;
    uint64 private _lastUpdatedAt;

    mapping(uint64 => RoundState) private _rounds;
    mapping(uint64 => mapping(address => bool)) private _hasReported;

    event ReserveReported(uint64 indexed roundId, address indexed reporter, uint256 availableBackingWbtx);
    event RoundDiverged(uint64 indexed roundId, uint256 minValue, uint256 maxValue, uint256 median);
    event ReserveFinalized(uint64 indexed roundId, uint256 availableBackingWbtx, uint256 reporterCount);
    event QuorumSet(uint256 quorum);
    event DeviationBpsSet(uint16 deviationBps);
    event OperationalBufferSet(uint256 operationalBufferWbtx);
    event MaxStalenessSet(uint64 maxStaleness);
    event Halted(address indexed account);
    event Unhalted(address indexed account);
    event CustodyCommitmentSet(bytes32 custodyCommitment);

    error BadQuorum();
    error BadDeviationBps();
    error BadRound();
    error AlreadyReported();
    error TooManyReports();
    /// @notice X-3: `setCustodyCommitment` rejects `bytes32(0)` — a zero pin is
    ///         indistinguishable from "not yet pinned" and must never be set
    ///         explicitly (it would silently re-enable the fail-closed gate's
    ///         exact zero-sentinel from a governance call, defeating its point).
    error ZeroCustodyCommitment();
    /// @notice X-3: `reportReserve`'s `custodyCommitment_` argument does not
    ///         equal the currently-pinned `custodyCommitment` (or no commitment
    ///         has been pinned yet) — the report is refused before it can ever
    ///         count toward quorum.
    error WrongCustodyCommitment();

    constructor(
        address admin,
        uint48 adminDelay,
        uint64 maxStaleness_,
        uint256 quorum_,
        uint16 deviationBps_,
        uint256 operationalBufferWbtx_
    ) AccessControlDefaultAdminRules(adminDelay, admin) {
        if (quorum_ < 2) revert BadQuorum();
        if (deviationBps_ > BPS_DENOMINATOR) revert BadDeviationBps();

        maxStaleness = maxStaleness_;
        quorum = quorum_;
        deviationBps = deviationBps_;
        operationalBufferWbtx = operationalBufferWbtx_;

        emit MaxStalenessSet(maxStaleness_);
        emit QuorumSet(quorum_);
        emit DeviationBpsSet(deviationBps_);
        emit OperationalBufferSet(operationalBufferWbtx_);
    }

    /// @notice Submit this round's reserve reading. Rounds are strictly
    ///         monotonic: `roundId` must be exactly `lastFinalizedRound + 1`,
    ///         so a round can never be skipped, repeated, or moved backwards.
    ///         Each reporter may report at most once per round. Once at least
    ///         `quorum` reports have been collected, finalization is attempted
    ///         on every subsequent report until the reports agree within
    ///         `deviationBps` of their median.
    ///
    ///         X-3: `custodyCommitment_` must equal the currently-pinned
    ///         {custodyCommitment} exactly (reverts {WrongCustodyCommitment}
    ///         otherwise, including while unpinned) — every report is bound to
    ///         the SAME, census-registered, disjoint-from-native custody script
    ///         set the pin identifies, so a report can never be silently
    ///         re-targeted at a different (e.g. native) custody script.
    function reportReserve(uint64 roundId, uint256 availableBackingWbtx_, bytes32 custodyCommitment_)
        external
        onlyRole(REPORTER_ROLE)
    {
        if (custodyCommitment == bytes32(0) || custodyCommitment_ != custodyCommitment) {
            revert WrongCustodyCommitment();
        }
        if (roundId != lastFinalizedRound + 1) revert BadRound();
        if (_hasReported[roundId][msg.sender]) revert AlreadyReported();

        RoundState storage round = _rounds[roundId];
        if (round.values.length >= MAX_REPORTS_PER_ROUND) revert TooManyReports();

        _hasReported[roundId][msg.sender] = true;
        round.values.push(availableBackingWbtx_);
        emit ReserveReported(roundId, msg.sender, availableBackingWbtx_);

        if (round.values.length >= quorum) {
            _tryFinalize(roundId, round);
        }
    }

    /// @notice Permissionless finalization retry for the current round. Needed
    ///         after governance widens `deviationBps` (or lowers `quorum`) for
    ///         a round that already diverged: no new report may be available to
    ///         trigger `_tryFinalize`, and without this poke the gate would
    ///         stay stale until a fresh reporter is provisioned.
    function finalizeRound() external {
        uint64 roundId = lastFinalizedRound + 1;
        RoundState storage round = _rounds[roundId];
        if (round.values.length < quorum) revert BadRound();
        _tryFinalize(roundId, round);
    }

    function _tryFinalize(uint64 roundId, RoundState storage round) private {
        uint256 len = round.values.length;
        uint256[] memory sorted = new uint256[](len);
        for (uint256 i = 0; i < len; i++) {
            sorted[i] = round.values[i];
        }
        _insertionSort(sorted);

        uint256 median = len % 2 == 1 ? sorted[len / 2] : sorted[(len / 2) - 1];
        uint256 minValue = sorted[0];
        uint256 maxValue = sorted[len - 1];
        uint256 allowedDelta = (median * deviationBps) / BPS_DENOMINATOR;

        if (maxValue - minValue > allowedDelta) {
            emit RoundDiverged(roundId, minValue, maxValue, median);
            return;
        }

        _availableBackingWbtx = median;
        _lastUpdatedAt = uint64(block.timestamp);
        lastFinalizedRound = roundId;
        delete _rounds[roundId];

        emit ReserveFinalized(roundId, median, len);
    }

    function _insertionSort(uint256[] memory arr) private pure {
        for (uint256 i = 1; i < arr.length; i++) {
            uint256 key = arr[i];
            uint256 j = i;
            while (j > 0 && arr[j - 1] > key) {
                arr[j] = arr[j - 1];
                j--;
            }
            arr[j] = key;
        }
    }

    function setQuorum(uint256 quorum_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (quorum_ < 2) revert BadQuorum();
        quorum = quorum_;
        emit QuorumSet(quorum_);
    }

    function setDeviationBps(uint16 deviationBps_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (deviationBps_ > BPS_DENOMINATOR) revert BadDeviationBps();
        deviationBps = deviationBps_;
        emit DeviationBpsSet(deviationBps_);
    }

    function setOperationalBuffer(uint256 operationalBufferWbtx_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        operationalBufferWbtx = operationalBufferWbtx_;
        emit OperationalBufferSet(operationalBufferWbtx_);
    }

    function setMaxStaleness(uint64 maxStaleness_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        maxStaleness = maxStaleness_;
        emit MaxStalenessSet(maxStaleness_);
    }

    /// @notice X-3: pin (or re-pin) the custody commitment every future
    ///         {reportReserve} must match. Governance-only. Rejects
    ///         `bytes32(0)` ({ZeroCustodyCommitment}) — the pin can only be
    ///         moved between two genuine (non-zero) census commitments, never
    ///         reset to the "unpinned" sentinel, so `isHealthy` cannot be
    ///         un-fail-closed by accident.
    function setCustodyCommitment(bytes32 custodyCommitment_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (custodyCommitment_ == bytes32(0)) revert ZeroCustodyCommitment();
        custodyCommitment = custodyCommitment_;
        emit CustodyCommitmentSet(custodyCommitment_);
    }

    /// @notice Independent emergency halt. While halted, `isHealthy` always
    ///         returns false regardless of the underlying reserve data.
    function halt() external onlyRole(HALTER_ROLE) {
        halted = true;
        emit Halted(msg.sender);
    }

    /// @notice Only governance (not the halter) can clear an emergency halt.
    function unhalt() external onlyRole(DEFAULT_ADMIN_ROLE) {
        halted = false;
        emit Unhalted(msg.sender);
    }

    /// @notice Number of reports collected so far for `roundId` (0 once the
    ///         round has finalized and its storage is cleared).
    function reportCount(uint64 roundId) external view returns (uint256) {
        return _rounds[roundId].values.length;
    }

    /// @notice Whether `reporter` has already reported for `roundId`.
    function hasReported(uint64 roundId, address reporter) external view returns (bool) {
        return _hasReported[roundId][reporter];
    }

    function availableBackingWbtx() external view returns (uint256) {
        return _availableBackingWbtx;
    }

    function lastUpdatedAt() external view returns (uint64) {
        return _lastUpdatedAt;
    }

    function isHealthy(uint256 postMintSupply, uint256 queuedMintWbtx, uint256 pendingRedeemWbtx)
        external
        view
        returns (bool)
    {
        if (halted) return false;
        // X-3: fail-closed until a custody commitment is pinned — an
        // unpinned reserve figure has no bound, publicly-falsifiable custody
        // script set, so it can never be treated as healthy backing.
        if (custodyCommitment == bytes32(0)) return false;

        uint64 updatedAt = _lastUpdatedAt;
        if (updatedAt == 0) return false;

        uint64 staleAfter = maxStaleness;
        // Reserve freshness is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (staleAfter != 0 && block.timestamp > uint256(updatedAt) + staleAfter) return false;

        return postMintSupply + queuedMintWbtx + pendingRedeemWbtx + operationalBufferWbtx <= _availableBackingWbtx;
    }
}
