// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IReserveGate {
    function availableBackingWbtx() external view returns (uint256);
    function lastUpdatedAt() external view returns (uint64);
    function isHealthy(uint256 postMintSupply, uint256 queuedMintWbtx, uint256 pendingRedeemWbtx)
        external
        view
        returns (bool);
}
