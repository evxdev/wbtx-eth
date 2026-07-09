// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { IReserveGate } from "../interfaces/IReserveGate.sol";

/// @title ManualReserveGate
/// @notice Strict reserve gate for testnet/devnet and initial operational
///         wiring. A production deployment may replace this with a Chainlink-style
///         or proof-backed reserve feed behind the same interface.
contract ManualReserveGate is IReserveGate, AccessControlDefaultAdminRules {
    bytes32 public constant REPORTER_ROLE = keccak256("REPORTER_ROLE");

    uint256 private _availableBackingWbtx;
    uint64 private _lastUpdatedAt;
    uint64 public maxStaleness;

    event ReserveReported(uint256 availableBackingWbtx, uint64 updatedAt);
    event MaxStalenessSet(uint64 maxStaleness);

    error StaleReserve();

    constructor(address admin, uint48 adminDelay, uint64 maxStaleness_)
        AccessControlDefaultAdminRules(adminDelay, admin)
    {
        maxStaleness = maxStaleness_;
        emit MaxStalenessSet(maxStaleness_);
    }

    function reportReserve(uint256 availableBackingWbtx_) external onlyRole(REPORTER_ROLE) {
        _availableBackingWbtx = availableBackingWbtx_;
        _lastUpdatedAt = uint64(block.timestamp);
        emit ReserveReported(availableBackingWbtx_, _lastUpdatedAt);
    }

    function setMaxStaleness(uint64 maxStaleness_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        maxStaleness = maxStaleness_;
        emit MaxStalenessSet(maxStaleness_);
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
        uint64 updatedAt = _lastUpdatedAt;
        if (updatedAt == 0) return false;
        uint64 staleAfter = maxStaleness;
        // Reserve freshness is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (staleAfter != 0 && block.timestamp > uint256(updatedAt) + staleAfter) return false;
        return postMintSupply + queuedMintWbtx + pendingRedeemWbtx <= _availableBackingWbtx;
    }
}
