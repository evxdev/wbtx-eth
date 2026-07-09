// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { Hashes } from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import { RobinhoodWBTX } from "../contracts/RobinhoodWBTX.sol";
import { RobinhoodWBTXBridge } from "../contracts/RobinhoodWBTXBridge.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { RobinhoodWBTXEVXVerifier } from "../contracts/verifiers/RobinhoodWBTXEVXVerifier.sol";

contract SmokeRobinhoodWBTX is Script {
    uint256 internal constant SAT_SCALE = 1e10;

    function run() external {
        uint256 actorPk = vm.envUint("RH_WBTX_SMOKE_PRIVATE_KEY");
        address actor = vm.addr(actorPk);
        RobinhoodWBTX token = RobinhoodWBTX(vm.envAddress("RH_WBTX_TOKEN"));
        RobinhoodWBTXBridge bridge = RobinhoodWBTXBridge(vm.envAddress("RH_WBTX_BRIDGE"));

        uint256 balanceBefore = token.balanceOf(actor);
        uint256 supplyBefore = token.totalSupply();
        uint256 pendingBefore = bridge.pendingRedeemWbtx();
        uint64 mintSat = 3;
        uint256 mintWbtx = uint256(mintSat) * SAT_SCALE;

        RobinhoodWBTXBridge.MintParams memory mintParams = RobinhoodWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(abi.encode("rh-wbtx-smoke-deposit", block.chainid, block.timestamp, supplyBefore)),
            sourceVout: uint32(block.timestamp % type(uint32).max),
            to: actor,
            amountSat: mintSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });

        bytes memory mintProof = _proof(bridge.mintDigest(mintParams), 2);

        vm.startBroadcast(actorPk);
        bridge.mint(mintParams, mintProof);
        require(token.balanceOf(actor) == balanceBefore + mintWbtx, "smoke mint balance");
        require(token.totalSupply() == supplyBefore + mintWbtx, "smoke mint supply");

        uint256 redeemWbtx = 2 * SAT_SCALE;
        token.approve(address(bridge), redeemWbtx);
        // Valid BTX P2MR (witness v2) scriptPubKey: OP_2 PUSH32 <32-byte root>.
        uint256 redeemId = bridge.requestRedeem(
            redeemWbtx, hex"52200000000000000000000000000000000000000000000000000000000000000001"
        );
        require(bridge.pendingRedeemWbtx() == pendingBefore + redeemWbtx, "smoke redeem pending");
        require(token.balanceOf(address(bridge)) >= redeemWbtx, "smoke redeem escrow");

        bytes32 payoutTxid = keccak256(abi.encode("rh-wbtx-smoke-payout", redeemId, block.timestamp));
        uint32 payoutVout = 0;
        uint64 fulfillExpiry = uint64(block.timestamp + 1 days);
        bytes32 committeeMode = bridge.PROOF_MODE_COMMITTEE();
        bytes memory redeemProof =
            _proof(bridge.redeemFulfillmentDigest(redeemId, payoutTxid, payoutVout, fulfillExpiry, committeeMode), 2);
        bridge.fulfillRedeem(redeemId, payoutTxid, payoutVout, fulfillExpiry, committeeMode, redeemProof);
        vm.stopBroadcast();

        require(bridge.pendingRedeemWbtx() == pendingBefore, "smoke fulfill pending");
        require(token.totalSupply() == supplyBefore + mintWbtx - redeemWbtx, "smoke fulfill supply");
        require(token.balanceOf(actor) == balanceBefore + mintWbtx - redeemWbtx, "smoke fulfill balance");

        _runEvxLcLeg(token, bridge, actor, actorPk);
    }

    /// @notice Phase-2 EVX_LC live leg: dev EVX validators sign a checkpoint
    ///         whose commitmentRoot is a 2-leaf tree [depositLeaf, payoutLeaf],
    ///         then a mint and a redeem-fulfillment are driven through the real
    ///         light client + verifier + bridge over JSON-RPC.
    function _runEvxLcLeg(RobinhoodWBTX token, RobinhoodWBTXBridge bridge, address actor, uint256 actorPk) internal {
        EVXValidatorLightClient lightClient = EVXValidatorLightClient(vm.envAddress("RH_WBTX_EVX_LC"));
        RobinhoodWBTXEVXVerifier evxVerifier = RobinhoodWBTXEVXVerifier(vm.envAddress("RH_WBTX_EVX_VERIFIER"));
        bytes32 proofMode = bridge.PROOF_MODE_EVX_LC();

        uint256 balanceBefore = token.balanceOf(actor);
        uint256 supplyBefore = token.totalSupply();

        uint64 mintSat = 3;
        uint256 mintWbtx = uint256(mintSat) * SAT_SCALE;
        RobinhoodWBTXBridge.MintParams memory mintParams = RobinhoodWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(
                abi.encode("rh-wbtx-smoke-evxlc-deposit", block.chainid, block.timestamp, supplyBefore)
            ),
            sourceVout: uint32((block.timestamp + 1) % type(uint32).max),
            to: actor,
            amountSat: mintSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: proofMode
        });

        // Valid BTX P2MR (witness v2) scriptPubKey: OP_2 PUSH32 <32-byte root>.
        bytes memory redeemDestination = hex"52200000000000000000000000000000000000000000000000000000000000000002";
        uint64 redeemSat = 2;
        uint256 redeemWbtx = uint256(redeemSat) * SAT_SCALE;
        bytes32 redeemDestinationHash = sha256(redeemDestination);
        bytes32 payoutTxid = keccak256(abi.encode("rh-wbtx-smoke-evxlc-payout", block.timestamp));
        uint32 payoutVout = 0;
        uint64 fulfillExpiry = uint64(block.timestamp + 1 days);
        uint256 expectedRedeemId = bridge.redeemNonce() + 1;

        bytes32 depositLeaf = evxVerifier.depositLeaf(
            mintParams.sourceChainId,
            mintParams.sourceTxid,
            mintParams.sourceVout,
            mintParams.to,
            mintParams.amountSat,
            mintParams.destinationChainId,
            mintParams.proofMode
        );
        bytes32 payoutLeaf = evxVerifier.payoutLeaf(
            expectedRedeemId, payoutTxid, payoutVout, redeemDestinationHash, redeemSat, proofMode
        );
        bytes32 commitmentRoot = Hashes.commutativeKeccak256(depositLeaf, payoutLeaf);

        uint64 checkpointHeight = lightClient.latestHeight() + 1;
        bytes32 checkpointDigest = lightClient.checkpointDigest(checkpointHeight, commitmentRoot);
        bytes[] memory checkpointSigs = _evxValidatorProof(checkpointDigest, 3);

        bytes32[] memory depositProof = new bytes32[](1);
        depositProof[0] = payoutLeaf;
        bytes memory mintProof = abi.encode(mintParams, checkpointHeight, depositProof);

        bytes32[] memory payoutProof = new bytes32[](1);
        payoutProof[0] = depositLeaf;

        vm.startBroadcast(actorPk);
        lightClient.submitCheckpoint(checkpointHeight, commitmentRoot, checkpointSigs);

        bridge.mint(mintParams, mintProof);
        require(token.balanceOf(actor) == balanceBefore + mintWbtx, "smoke evxlc mint balance");
        require(token.totalSupply() == supplyBefore + mintWbtx, "smoke evxlc mint supply");

        token.approve(address(bridge), redeemWbtx);
        uint256 redeemId = bridge.requestRedeem(redeemWbtx, redeemDestination);
        require(redeemId == expectedRedeemId, "smoke evxlc redeem id");

        bytes memory redeemProof =
            abi.encode(redeemId, payoutTxid, payoutVout, fulfillExpiry, checkpointHeight, payoutProof);
        bridge.fulfillRedeem(redeemId, payoutTxid, payoutVout, fulfillExpiry, proofMode, redeemProof);
        vm.stopBroadcast();

        require(token.totalSupply() == supplyBefore + mintWbtx - redeemWbtx, "smoke evxlc fulfill supply");
        require(token.balanceOf(actor) == balanceBefore + mintWbtx - redeemWbtx, "smoke evxlc fulfill balance");
    }

    function _evxValidatorProof(bytes32 digest, uint256 n) internal pure returns (bytes[] memory) {
        uint256[] memory pks = new uint256[](4);
        pks[0] = uint256(keccak256("rh-wbtx-dev-evx-validator-1"));
        pks[1] = uint256(keccak256("rh-wbtx-dev-evx-validator-2"));
        pks[2] = uint256(keccak256("rh-wbtx-dev-evx-validator-3"));
        pks[3] = uint256(keccak256("rh-wbtx-dev-evx-validator-4"));
        address[] memory addrs = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            addrs[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < 4; i++) {
            for (uint256 j = i + 1; j < 4; j++) {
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
        return sigs;
    }

    function _proof(bytes32 digest, uint256 n) internal pure returns (bytes memory) {
        uint256[] memory pks = new uint256[](3);
        pks[0] = uint256(keccak256("rh-wbtx-dev-signer-1"));
        pks[1] = uint256(keccak256("rh-wbtx-dev-signer-2"));
        pks[2] = uint256(keccak256("rh-wbtx-dev-signer-3"));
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
