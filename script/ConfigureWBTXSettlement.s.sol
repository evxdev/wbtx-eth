// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";

interface IConfigureWBTXSettlementAdminExecutor {
    function execute(address target, bytes calldata data) external returns (bytes memory);
}

/// @title ConfigureWBTXSettlement
/// @notice Post-deploy wiring script for a `WBTXSettlement` whose admin is NOT its deployer —
///         always the case for `ETH_WBTX_MODE=production` (mirrors `ConfigureEthereumWBTX` /
///         `DeployWBTXSettlement`'s production gate, which forces admin/deployer separation).
/// @dev Direct mode must be broadcast BY the admin. Contract-admin mode must set
///      `ETH_WBTX_SETTLEMENT_ADMIN_EXECUTOR=admin`, and the broadcaster must be authorized by that
///      executor/timelock/multisig (same `execute(address,bytes)` shim shape as
///      `ConfigureEthereumWBTX`/`SimulatorAdminExecutor`). Idempotent: allowlisting an
///      already-allowlisted asset, granting an already-held role, or (un)pausing to the already-set
///      value are all skipped, so this can be re-run freely against a live deployment without ever
///      re-executing a no-op admin call.
///
///      IMPORTANT (same caveat as ConfigureEthereumWBTX): `vm.startBroadcast`/`stopBroadcast`
///      cheatcode state is NOT rolled back by a Solidity revert, so every condition that can
///      revert is validated BEFORE `startBroadcast()`, never inside it.
contract ConfigureWBTXSettlement is Script {
    error NotAdmin();

    function run() external {
        address broadcaster = tx.origin;
        WBTXSettlement settlement = WBTXSettlement(vm.envAddress("ETH_WBTX_SETTLEMENT"));
        address admin = settlement.defaultAdmin();

        address pauser = vm.envOr("ETH_WBTX_SETTLEMENT_PAUSER", admin);
        address rescuer = vm.envOr("ETH_WBTX_SETTLEMENT_RESCUER", admin);
        bool desiredCreatesPaused = vm.envOr("ETH_WBTX_SETTLEMENT_CREATES_PAUSED", false);
        bool desiredFillsPaused = vm.envOr("ETH_WBTX_SETTLEMENT_FILLS_PAUSED", false);
        address[] memory counterAssets = _loadConfiguredCounterAssets();

        bool directAdmin = admin == broadcaster;
        IConfigureWBTXSettlementAdminExecutor executor;
        address executorAddr;
        if (!directAdmin) {
            executorAddr = vm.envOr("ETH_WBTX_SETTLEMENT_ADMIN_EXECUTOR", address(0));
            if (executorAddr != admin || executorAddr.code.length == 0) revert NotAdmin();
            executor = IConfigureWBTXSettlementAdminExecutor(executorAddr);
        }

        vm.startBroadcast();
        _configure(
            executor,
            directAdmin,
            settlement,
            admin,
            pauser,
            rescuer,
            desiredCreatesPaused,
            desiredFillsPaused,
            counterAssets
        );
        vm.stopBroadcast();

        console.log("ConfigureWBTXSettlement: wiring complete for admin", admin);
        console.log("ConfigureWBTXSettlement: settlement", address(settlement));
    }

    function _configure(
        IConfigureWBTXSettlementAdminExecutor executor,
        bool directAdmin,
        WBTXSettlement settlement,
        address admin,
        address pauser,
        address rescuer,
        bool desiredCreatesPaused,
        bool desiredFillsPaused,
        address[] memory counterAssets
    ) private {
        if (!settlement.hasRole(settlement.PAUSER_ROLE(), pauser)) {
            _call(
                executor,
                directAdmin,
                address(settlement),
                abi.encodeCall(settlement.grantRole, (settlement.PAUSER_ROLE(), pauser))
            );
        }
        if (!settlement.hasRole(settlement.RESCUER_ROLE(), rescuer)) {
            _call(
                executor,
                directAdmin,
                address(settlement),
                abi.encodeCall(settlement.grantRole, (settlement.RESCUER_ROLE(), rescuer))
            );
        }

        for (uint256 i = 0; i < counterAssets.length; i++) {
            address asset = counterAssets[i];
            if (asset == address(0)) continue; // ETH is implicitly allowed; never allowlisted.
            if (!settlement.counterAssetAllowed(asset)) {
                _call(executor, directAdmin, address(settlement), abi.encodeCall(settlement.allowCounterAsset, (asset)));
            }
        }

        // Pause defaults: only issue a transaction if the on-chain flag disagrees with the
        // desired value, so a normal re-run (desired == unpaused, already unpaused, which is also
        // the as-constructed default — see WBTXSettlement's `createsPaused`/`fillsPaused` bool
        // defaults) is a pure no-op. `setCreatesPaused`/`setFillsPaused` require PAUSER_ROLE on
        // msg.sender, and this script's broadcaster is admin (or admin's executor) — so this is
        // only attempted when `pauser == admin`, i.e. the broadcaster itself already holds
        // PAUSER_ROLE (granted above if not already held). If `pauser != admin`, correcting a
        // paused deployment's flags must be done by that pauser directly.
        if (pauser == admin) {
            if (settlement.createsPaused() != desiredCreatesPaused) {
                _call(
                    executor,
                    directAdmin,
                    address(settlement),
                    abi.encodeCall(settlement.setCreatesPaused, (desiredCreatesPaused))
                );
            }
            if (settlement.fillsPaused() != desiredFillsPaused) {
                _call(
                    executor,
                    directAdmin,
                    address(settlement),
                    abi.encodeCall(settlement.setFillsPaused, (desiredFillsPaused))
                );
            }
        }
    }

    /// @dev Mirrors `DeployWBTXSettlement._loadConfiguredCounterAssets` exactly, so the same env
    ///      vars used at deploy time can be re-applied idempotently post-deploy (e.g. allowlisting
    ///      an asset added after initial deployment).
    function _loadConfiguredCounterAssets() internal view returns (address[] memory) {
        address[] memory tmp = new address[](35);
        uint256 n;
        address usdc = vm.envOr("ETH_WBTX_SETTLEMENT_USDC", address(0));
        if (usdc != address(0)) tmp[n++] = usdc;
        address usdt = vm.envOr("ETH_WBTX_SETTLEMENT_USDT", address(0));
        if (usdt != address(0)) tmp[n++] = usdt;
        address wbtc = vm.envOr("ETH_WBTX_SETTLEMENT_WBTC", address(0));
        if (wbtc != address(0)) tmp[n++] = wbtc;
        for (uint256 i = 0; i < 32; i++) {
            address asset = vm.envOr(string.concat("ETH_WBTX_SETTLEMENT_COUNTERASSET_", vm.toString(i)), address(0));
            if (asset == address(0)) break;
            tmp[n++] = asset;
        }
        address[] memory out = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
        return out;
    }

    function _call(IConfigureWBTXSettlementAdminExecutor executor, bool directAdmin, address target, bytes memory data)
        private
    {
        if (directAdmin) {
            (bool ok, bytes memory ret) = target.call(data);
            if (!ok) _bubble(ret);
        } else {
            executor.execute(target, data);
        }
    }

    function _bubble(bytes memory ret) private pure {
        if (ret.length == 0) revert();
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }
}
