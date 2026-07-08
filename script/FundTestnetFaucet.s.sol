// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";

/// @notice Public-testnet helper that mints committee-authorized WBTX to a faucet
///         account after a local/dev Anvil reset.
contract FundTestnetFaucet is Script {
    uint256 internal constant DEFAULT_ANVIL_PK =
        0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;

    function run() external {
        uint256 funderPk = vm.envOr("ETH_WBTX_TESTNET_FUNDER_PRIVATE_KEY", DEFAULT_ANVIL_PK);
        address faucet = vm.envAddress("ETH_WBTX_TESTNET_FAUCET");
        EthereumWBTX token = EthereumWBTX(vm.envAddress("ETH_WBTX_TOKEN"));
        EthereumWBTXBridge bridge = EthereumWBTXBridge(vm.envAddress("ETH_WBTX_BRIDGE"));
        uint64 amountSat = uint64(vm.envOr("ETH_WBTX_TESTNET_FAUCET_MINT_SAT", uint256(10_000_000)));
        uint64 optimisticThresholdSat = bridge.optimisticThresholdSat();
        if (optimisticThresholdSat != 0 && bridge.guardianDelay() != 0 && amountSat > optimisticThresholdSat) {
            revert("amount exceeds immediate mint threshold");
        }

        uint256 balanceBefore = token.balanceOf(faucet);
        uint256 supplyBefore = token.totalSupply();
        EthereumWBTXBridge.MintParams memory params = EthereumWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(
                abi.encode(
                    "eth-wbtx-testnet-faucet",
                    block.chainid,
                    address(bridge),
                    faucet,
                    amountSat,
                    supplyBefore,
                    block.number,
                    block.timestamp
                )
            ),
            sourceVout: uint32(block.number % type(uint32).max),
            to: faucet,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 7 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });

        bytes memory proof = _proof(bridge.mintDigest(params), 2);

        vm.startBroadcast(funderPk);
        bridge.mint(params, proof);
        vm.stopBroadcast();

        require(token.balanceOf(faucet) == balanceBefore + uint256(amountSat) * bridge.SAT_SCALE(), "faucet balance");
    }

    function _proof(bytes32 digest, uint256 n) internal pure returns (bytes memory) {
        uint256[] memory pks = new uint256[](3);
        pks[0] = uint256(keccak256("eth-wbtx-dev-signer-1"));
        pks[1] = uint256(keccak256("eth-wbtx-dev-signer-2"));
        pks[2] = uint256(keccak256("eth-wbtx-dev-signer-3"));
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
        bytes[] memory sigs = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
        return abi.encode(sigs);
    }
}
