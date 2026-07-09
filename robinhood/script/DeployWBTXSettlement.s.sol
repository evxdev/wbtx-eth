// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { DevMockUSDC, DevMockUSDT, DevMockWBTC } from "../contracts/mocks/DevCounterAssetMocks.sol";

/// @title DeployWBTXSettlement
/// @notice Deploys `WBTXSettlement` beside an already-deployed Robinhood Chain WBTX stack (token +
///         bridge — see `DeployRobinhoodWBTX`), under the same `RH_WBTX_MODE` deploy-mode
///         convention: "dev" (default, off-mainnet only), "testnet", or "production".
/// @dev Mirrors `DeployRobinhoodWBTX`'s gating: production requires admin/deployer separation, a
///      timelock/multisig admin (`admin.code.length != 0`), a nonzero admin delay, a real
///      (already-deployed) token/bridge, and a non-empty set of REAL configured counter-asset
///      addresses (`RH_WBTX_SETTLEMENT_USDC`/`_USDT`/`_WBTC`/`_COUNTERASSET_<i>`). Dev mode, when
///      no counter-asset addresses are configured, deploys three throwaway mock ERC20 counter
///      assets (USDC-shaped/6-dec, USDT-shaped/no-return, WBTC-shaped/8-dec — see
///      `contracts/mocks/DevCounterAssetMocks.sol`) purely for local rehearsal; that branch is
///      structurally unreachable in production (production requires `counterAssets.length != 0`,
///      which forces the real-address branch). `ValidateRobinhoodWBTXReadiness.checkSettlementReadiness`
///      independently re-checks (via the `isDevMock()` marker) that no dev mock ever ends up
///      allowlisted in a production deployment, in case this script's gate is ever bypassed.
///      ETH (`address(0)`) is always an implicitly-allowed counter-asset (see
///      `WBTXSettlement._validateTermsAndComputeId`) and is never separately allowlisted here.
contract DeployWBTXSettlement is Script {
    uint256 internal constant ROBINHOOD_MAINNET = 4663;
    uint256 internal constant ROBINHOOD_TESTNET = 46630;

    enum DeployMode {
        Dev,
        Testnet,
        Production
    }

    function run() external {
        address deployer = tx.origin;
        DeployMode mode = _resolveMode();
        bool production = mode == DeployMode.Production;
        bool dev = mode == DeployMode.Dev;

        // Mirrors DeployRobinhoodWBTX's RH-WBTX-R6 mainnet gate: fail on the mode FIRST.
        if (block.chainid == ROBINHOOD_MAINNET) {
            require(production, "robinhood mainnet requires RH_WBTX_MODE=production");
        }
        if (block.chainid == ROBINHOOD_TESTNET) {
            require(
                mode == DeployMode.Testnet || production,
                "robinhood testnet requires RH_WBTX_MODE=testnet or production"
            );
        }

        address token = vm.envAddress("RH_WBTX_TOKEN");
        address bridge = vm.envAddress("RH_WBTX_BRIDGE");

        address admin = vm.envOr("RH_WBTX_SETTLEMENT_ADMIN", deployer);
        uint48 adminDelay = uint48(
            vm.envOr(
                "RH_WBTX_SETTLEMENT_ADMIN_DELAY",
                uint256((block.chainid == ROBINHOOD_MAINNET || production) ? 2 days : 0)
            )
        );
        address pauser = vm.envOr("RH_WBTX_SETTLEMENT_PAUSER", admin);
        address rescuer = vm.envOr("RH_WBTX_SETTLEMENT_RESCUER", admin);

        address[] memory configuredCounterAssets = _loadConfiguredCounterAssets();

        if (production) {
            require(admin != deployer, "production admin must not be deployer");
            require(admin.code.length != 0, "production admin must be contract/timelock");
            require(adminDelay != 0, "production admin delay required");
            require(token.code.length != 0, "production token must be a deployed contract");
            require(bridge.code.length != 0, "production bridge must be a deployed contract");
            require(configuredCounterAssets.length != 0, "production requires configured counter assets");
        }
        if (mode == DeployMode.Testnet) {
            require(token.code.length != 0, "testnet token must be a deployed contract");
            require(bridge.code.length != 0, "testnet bridge must be a deployed contract");
        }

        // Only reachable off-production (see the production require above), and only when the
        // operator hasn't configured any real counter-asset addresses.
        bool deployDevMocks = dev && configuredCounterAssets.length == 0;

        vm.startBroadcast();

        WBTXSettlement settlement = new WBTXSettlement(IERC20(token), bridge, admin, adminDelay);

        address[] memory erc20CounterAssets;
        if (deployDevMocks) {
            DevMockUSDC usdc = new DevMockUSDC();
            DevMockUSDT usdt = new DevMockUSDT();
            DevMockWBTC wbtc = new DevMockWBTC();
            usdc.mint(deployer, 1_000_000e6);
            usdt.mint(deployer, 1_000_000e6);
            wbtc.mint(deployer, 1_000e8);
            erc20CounterAssets = new address[](3);
            erc20CounterAssets[0] = address(usdc);
            erc20CounterAssets[1] = address(usdt);
            erc20CounterAssets[2] = address(wbtc);
        } else {
            erc20CounterAssets = configuredCounterAssets;
        }

        bool adminWiringExecuted;
        if (admin == deployer) {
            settlement.grantRole(settlement.PAUSER_ROLE(), pauser);
            settlement.grantRole(settlement.RESCUER_ROLE(), rescuer);
            for (uint256 i = 0; i < erc20CounterAssets.length; i++) {
                settlement.allowCounterAsset(erc20CounterAssets[i]);
            }
            adminWiringExecuted = true;
        } else {
            console.log("Admin is not deployer; run ConfigureWBTXSettlement as admin/timelock.");
        }

        vm.stopBroadcast();

        _writeDeployment(mode, production, adminWiringExecuted, settlement, admin, adminDelay, erc20CounterAssets);

        console.log("WBTXSettlement", address(settlement));
        console.log("WBTXSettlement admin", admin);
        for (uint256 i = 0; i < erc20CounterAssets.length; i++) {
            console.log("WBTXSettlement counterAsset", erc20CounterAssets[i]);
        }
    }

    function _resolveMode() internal view returns (DeployMode mode) {
        string memory raw = vm.envOr("RH_WBTX_MODE", string("dev"));
        bytes32 h = keccak256(bytes(raw));
        if (h == keccak256(bytes("dev"))) {
            mode = DeployMode.Dev;
        } else if (h == keccak256(bytes("testnet"))) {
            mode = DeployMode.Testnet;
        } else if (h == keccak256(bytes("production"))) {
            mode = DeployMode.Production;
        } else {
            revert("unknown RH_WBTX_MODE (expected dev|testnet|production)");
        }
    }

    /// @dev Named convenience vars first (USDC/USDT/WBTC), then an open-ended
    ///      `RH_WBTX_SETTLEMENT_COUNTERASSET_<i>` list, mirroring
    ///      `DeployRobinhoodWBTX._loadSigners`'s indexed-env-var convention.
    function _loadConfiguredCounterAssets() internal view returns (address[] memory) {
        address[] memory tmp = new address[](35);
        uint256 n;
        address usdc = vm.envOr("RH_WBTX_SETTLEMENT_USDC", address(0));
        if (usdc != address(0)) tmp[n++] = usdc;
        address usdt = vm.envOr("RH_WBTX_SETTLEMENT_USDT", address(0));
        if (usdt != address(0)) tmp[n++] = usdt;
        address wbtc = vm.envOr("RH_WBTX_SETTLEMENT_WBTC", address(0));
        if (wbtc != address(0)) tmp[n++] = wbtc;
        for (uint256 i = 0; i < 32; i++) {
            address asset = vm.envOr(string.concat("RH_WBTX_SETTLEMENT_COUNTERASSET_", vm.toString(i)), address(0));
            if (asset == address(0)) break;
            tmp[n++] = asset;
        }
        address[] memory out = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
        return out;
    }

    /// @notice Records `WBTXSettlement`'s address/codehash/allowlist into the deployment manifest.
    ///         If the manifest already exists (the normal case — `DeployRobinhoodWBTX` runs first),
    ///         this MERGES in additively via keyed `vm.writeJson`, touching only
    ///         `.contracts.WBTXSettlement`, `.contractsCodehash.WBTXSettlement`, and `.settlement`
    ///         (matching `manifests/canonical-manifest.schema.json`'s additive `settlement` block)
    ///         — every other field DeployRobinhoodWBTX wrote is left byte-identical. If no manifest
    ///         exists yet (standalone rehearsal), a minimal fresh one is written instead.
    function _writeDeployment(
        DeployMode mode,
        bool production,
        bool adminWiringExecuted,
        WBTXSettlement settlement,
        address admin,
        uint48 adminDelay,
        address[] memory erc20CounterAssets
    ) internal {
        string memory path = vm.envOr("RH_WBTX_SETTLEMENT_DEPLOYMENT_OUT", string("simulator/.out/addresses.json"));

        string memory settlementKey = "settlementObj";
        vm.serializeAddress(settlementKey, "contract", address(settlement));
        string memory settlementJson = vm.serializeAddress(settlementKey, "allowedCounterAssets", erc20CounterAssets);

        string memory addrJson = string.concat('"', vm.toString(address(settlement)), '"');
        string memory codehashJson = string.concat('"', vm.toString(address(settlement).codehash), '"');

        if (vm.exists(path)) {
            vm.writeJson(settlementJson, path, ".settlement");
            vm.writeJson(addrJson, path, ".contracts.WBTXSettlement");
            vm.writeJson(codehashJson, path, ".contractsCodehash.WBTXSettlement");
        } else {
            string memory root = "deployment";
            vm.serializeUint(root, "chainId", block.chainid);
            vm.serializeString(
                root,
                "status",
                production ? "production-candidate" : (mode == DeployMode.Testnet ? "testnet" : "local-dev")
            );
            vm.serializeBool(root, "productionWired", production && adminWiringExecuted);
            vm.serializeAddress(root, "admin", admin);
            vm.serializeUint(root, "adminDelay", adminDelay);

            string memory contractsKey = "contracts";
            string memory contractsJson = vm.serializeAddress(contractsKey, "WBTXSettlement", address(settlement));
            vm.serializeString(root, "contracts", contractsJson);

            string memory codehashKey = "contractsCodehash";
            string memory codehashObjJson =
                vm.serializeBytes32(codehashKey, "WBTXSettlement", address(settlement).codehash);
            vm.serializeString(root, "contractsCodehash", codehashObjJson);

            string memory finalJson = vm.serializeString(root, "settlement", settlementJson);
            vm.writeJson(finalJson, path);
        }
    }
}
