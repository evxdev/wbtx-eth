// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { RobinhoodWBTX } from "../contracts/RobinhoodWBTX.sol";
import { RobinhoodWBTXBridge } from "../contracts/RobinhoodWBTXBridge.sol";

/// @notice Drives one full pilot round trip from a self-hosted BTX pilot chain
///         object set into the live Robinhood testnet contracts:
///         BTX deposit object -> rhWBTX mint -> market handoff transfer ->
///         redeem request -> BTX payout object -> fulfillment burn.
contract SelfHostedBTXPilot is Script {
    uint256 internal constant SAT_SCALE = 1e10;

    function run() external {
        string memory phase = vm.envOr("RH_BTX_PILOT_PHASE", string("all"));
        bool openPhase = _eq(phase, "open") || _eq(phase, "all");
        bool fulfillPhase = _eq(phase, "fulfill") || _eq(phase, "all");
        require(openPhase || fulfillPhase, "unknown phase");

        uint256 sellerPk = vm.envOr("RH_BTX_PILOT_PRIVATE_KEY", uint256(0));
        if (sellerPk == 0) sellerPk = vm.envUint("PRIVATE_KEY");
        uint256 buyerPk =
            vm.envOr("RH_BTX_PILOT_BUYER_PRIVATE_KEY", uint256(keccak256("rh-wbtx-pilot-buyer")));
        address seller = vm.addr(sellerPk);
        address buyer = vm.addr(buyerPk);

        RobinhoodWBTX token = RobinhoodWBTX(vm.envAddress("RH_WBTX_TOKEN"));
        RobinhoodWBTXBridge bridge = RobinhoodWBTXBridge(vm.envAddress("RH_WBTX_BRIDGE"));

        bytes32 depositTxid = vm.envBytes32("RH_BTX_PILOT_DEPOSIT_TXID");
        uint64 mintSat = _envUint64("RH_BTX_PILOT_MINT_SAT", 5);
        uint64 transferSat = _envUint64("RH_BTX_PILOT_TRANSFER_SAT", 2);

        require(mintSat > 0, "mintSat=0");
        require(transferSat > 0, "transferSat=0");
        require(transferSat <= mintSat, "transferSat>mintSat");

        uint256 mintWbtx = uint256(mintSat) * SAT_SCALE;
        uint256 transferWbtx = uint256(transferSat) * SAT_SCALE;
        bytes32 committeeMode = bridge.PROOF_MODE_COMMITTEE();

        uint256 redeemId = vm.envOr("RH_BTX_PILOT_REDEEM_ID", uint256(0));

        if (openPhase) {
            uint32 depositVout = _envUint32("RH_BTX_PILOT_DEPOSIT_VOUT", 0);
            bytes memory redeemDestination = vm.envBytes("RH_BTX_PILOT_REDEEM_DESTINATION");
            uint256 expectedRedeemId = vm.envOr("RH_BTX_PILOT_EXPECTED_REDEEM_ID", uint256(0));
            uint256 buyerGasTopUpWei = vm.envOr("RH_BTX_PILOT_BUYER_GAS_TOPUP_WEI", uint256(10000000000000));
            require(redeemDestination.length == 34, "destination length");

            uint256 supplyBefore = token.totalSupply();
            uint256 sellerBefore = token.balanceOf(seller);
            uint256 buyerBefore = token.balanceOf(buyer);
            uint256 pendingBefore = bridge.pendingRedeemWbtx();

            if (buyer.balance < buyerGasTopUpWei) {
                vm.startBroadcast(sellerPk);
                (bool ok,) = buyer.call{ value: buyerGasTopUpWei }("");
                require(ok, "buyer gas top-up failed");
                vm.stopBroadcast();
            }

            RobinhoodWBTXBridge.MintParams memory mintParams = RobinhoodWBTXBridge.MintParams({
                sourceChainId: bridge.btxChainId(),
                sourceTxid: depositTxid,
                sourceVout: depositVout,
                to: seller,
                amountSat: mintSat,
                expiry: uint64(block.timestamp + 1 days),
                destinationChainId: block.chainid,
                proofMode: committeeMode
            });
            bytes memory mintProof = _committeeProof(bridge.mintDigest(mintParams), 2);

            vm.startBroadcast(sellerPk);
            bridge.mint(mintParams, mintProof);
            require(token.transfer(buyer, transferWbtx), "buyer transfer failed");
            vm.stopBroadcast();

            require(token.totalSupply() == supplyBefore + mintWbtx, "mint supply");
            require(token.balanceOf(seller) == sellerBefore + mintWbtx - transferWbtx, "seller handoff");
            require(token.balanceOf(buyer) == buyerBefore + transferWbtx, "buyer handoff");

            vm.startBroadcast(buyerPk);
            token.approve(address(bridge), transferWbtx);
            redeemId = bridge.requestRedeem(transferWbtx, redeemDestination);
            vm.stopBroadcast();

            if (expectedRedeemId != 0) require(redeemId == expectedRedeemId, "redeem id drift");
            require(bridge.pendingRedeemWbtx() == pendingBefore + transferWbtx, "redeem pending");

            if (!fulfillPhase) {
                _writeSummary(
                    phase,
                    seller,
                    buyer,
                    address(token),
                    address(bridge),
                    depositTxid,
                    bytes32(0),
                    redeemId,
                    mintSat,
                    transferSat,
                    token.totalSupply(),
                    bridge.pendingRedeemWbtx()
                );
                return;
            }
        }

        require(redeemId != 0, "redeem id required");

        bytes32 payoutTxid = vm.envBytes32("RH_BTX_PILOT_PAYOUT_TXID");
        uint32 payoutVout = _envUint32("RH_BTX_PILOT_PAYOUT_VOUT", 0);
        uint256 pendingFulfillBefore = bridge.pendingRedeemWbtx();
        uint256 supplyFulfillBefore = token.totalSupply();
        uint64 fulfillExpiry = uint64(block.timestamp + 1 days);
        bytes memory fulfillProof = _committeeProof(
            bridge.redeemFulfillmentDigest(redeemId, payoutTxid, payoutVout, fulfillExpiry, committeeMode),
            2
        );

        vm.startBroadcast(sellerPk);
        bridge.fulfillRedeem(redeemId, payoutTxid, payoutVout, fulfillExpiry, committeeMode, fulfillProof);
        vm.stopBroadcast();

        require(bridge.pendingRedeemWbtx() == pendingFulfillBefore - transferWbtx, "fulfill pending");
        require(token.totalSupply() == supplyFulfillBefore - transferWbtx, "fulfill supply");

        _writeSummary(
            phase,
            seller,
            buyer,
            address(token),
            address(bridge),
            depositTxid,
            payoutTxid,
            redeemId,
            mintSat,
            transferSat,
            token.totalSupply(),
            bridge.pendingRedeemWbtx()
        );
    }

    function _committeeProof(bytes32 digest, uint256 n) internal pure returns (bytes memory) {
        uint256[] memory pks = new uint256[](3);
        pks[0] = uint256(keccak256("rh-wbtx-dev-signer-1"));
        pks[1] = uint256(keccak256("rh-wbtx-dev-signer-2"));
        pks[2] = uint256(keccak256("rh-wbtx-dev-signer-3"));
        address[] memory addrs = new address[](3);
        for (uint256 i = 0; i < 3; i++) addrs[i] = vm.addr(pks[i]);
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

    function _writeSummary(
        string memory phase,
        address seller,
        address buyer,
        address token,
        address bridge,
        bytes32 depositTxid,
        bytes32 payoutTxid,
        uint256 redeemId,
        uint64 mintSat,
        uint64 redeemSat,
        uint256 supplyAfter,
        uint256 pendingAfter
    ) internal {
        string memory root = "pilot";
        vm.serializeAddress(root, "seller", seller);
        vm.serializeAddress(root, "buyer", buyer);
        vm.serializeAddress(root, "token", token);
        vm.serializeAddress(root, "bridge", bridge);
        vm.serializeString(root, "phase", phase);
        vm.serializeBytes32(root, "depositTxid", depositTxid);
        vm.serializeBytes32(root, "payoutTxid", payoutTxid);
        vm.serializeUint(root, "redeemId", redeemId);
        vm.serializeUint(root, "mintSat", mintSat);
        vm.serializeUint(root, "redeemSat", redeemSat);
        vm.serializeUint(root, "supplyAfter", supplyAfter);
        string memory finalJson = vm.serializeUint(root, "pendingAfter", pendingAfter);
        string memory path = vm.envOr("RH_BTX_PILOT_OUT", string(".pilot/self-hosted-btx/latest-forge.json"));
        vm.writeJson(finalJson, path);
    }

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    function _envUint64(string memory key, uint256 defaultValue) internal view returns (uint64) {
        uint256 raw = vm.envOr(key, defaultValue);
        require(raw <= type(uint64).max, string.concat(key, " exceeds uint64"));
        return uint64(raw);
    }

    function _envUint32(string memory key, uint256 defaultValue) internal view returns (uint32) {
        uint256 raw = vm.envOr(key, defaultValue);
        require(raw <= type(uint32).max, string.concat(key, " exceeds uint32"));
        return uint32(raw);
    }
}
