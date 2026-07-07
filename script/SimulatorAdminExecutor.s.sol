// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";

/// @notice Simulator-only contract-admin shim for exercising the production
///         `admin != deployer` handoff path over JSON-RPC. It is intentionally
///         tiny: one owner can make this contract execute the exact admin calls
///         that a real timelock/multisig would execute in production.
contract SimulatorAdminExecutor {
    address public immutable owner;

    event Executed(address indexed target, bytes data, bytes result);

    error NotOwner();

    constructor(address owner_) {
        owner = owner_;
    }

    function execute(address target, bytes calldata data) external returns (bytes memory result) {
        if (msg.sender != owner) revert NotOwner();
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        emit Executed(target, data, ret);
        return ret;
    }
}

contract DeploySimulatorAdminExecutor is Script {
    function run() external {
        address owner = vm.envOr("ETH_WBTX_SIM_ADMIN_OWNER", tx.origin);
        string memory path =
            vm.envOr("ETH_WBTX_SIM_ADMIN_OUT", string("simulator/.out/anvil/admin-executor.json"));

        vm.startBroadcast();
        SimulatorAdminExecutor executor = new SimulatorAdminExecutor(owner);
        vm.stopBroadcast();

        string memory root = "adminExecutor";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeAddress(root, "owner", owner);
        string memory json = vm.serializeAddress(root, "address", address(executor));
        vm.writeJson(json, path);

        console.log("SimulatorAdminExecutor", address(executor));
        console.log("SimulatorAdminExecutor owner", owner);
    }
}
