// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { IWBTXSettlement } from "../contracts/interfaces/IWBTXSettlement.sol";
import { DevMockUSDC, DevMockWBTC } from "../contracts/mocks/DevCounterAssetMocks.sol";

/// @title SmokeWBTXSettlement
/// @notice Contract-side settlement smoke (Workstream C4): funds a maker with real bridge-minted
///         wBTX, then exercises an upfront-funded ETH fill, an upfront-funded ERC20 (USDC-shaped)
///         fill, and an atomic EIP-2612 permit fill — each a REAL signed transaction against a live
///         Anvil RPC, mirroring `SmokeEthereumWBTX.s.sol`'s vm.sign-based pattern. It also creates
///         (but does not fill) a short-expiry agreement for the refund leg and records its
///         agreementId to a JSON fixture; genuine wall-clock time travel past that expiry can only
///         be done against the live Anvil node (`evm_increaseTime`, which a single forge-script
///         invocation cannot itself perform on the node it is broadcasting to — cheatcodes like
///         `vm.warp` only affect this script's own local simulation), so
///         `simulator/scripts/smoke-settlement.sh` drives that leg separately via plain `cast`.
contract SmokeWBTXSettlement is Script {
    uint256 internal constant SAT_SCALE = 1e10;

    // Matches OZ's private `ERC20Permit.PERMIT_TYPEHASH` byte-for-byte (computed the same way at
    // compile time, so there is no hand-copied hex literal to transcribe wrong).
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    function run() external {
        EthereumWBTX token = EthereumWBTX(vm.envAddress("ETH_WBTX_TOKEN"));
        EthereumWBTXBridge bridge = EthereumWBTXBridge(vm.envAddress("ETH_WBTX_BRIDGE"));
        WBTXSettlement settlement = WBTXSettlement(vm.envAddress("ETH_WBTX_SETTLEMENT"));
        DevMockUSDC usdc = DevMockUSDC(vm.envAddress("ETH_WBTX_SETTLEMENT_USDC"));
        DevMockWBTC wbtc = DevMockWBTC(vm.envAddress("ETH_WBTX_SETTLEMENT_WBTC"));

        uint256 makerPk =
            vm.envOr("ETH_WBTX_SETTLEMENT_MAKER_PK", uint256(keccak256("eth-wbtx-settlement-smoke-maker")));
        uint256 takerPk =
            vm.envOr("ETH_WBTX_SETTLEMENT_TAKER_PK", uint256(keccak256("eth-wbtx-settlement-smoke-taker")));
        address maker = vm.addr(makerPk);
        address taker = vm.addr(takerPk);

        _fundActors(token, bridge, usdc, wbtc, maker, taker);
        _ethLeg(settlement, token, maker, makerPk, taker, takerPk);
        _usdcLeg(settlement, token, usdc, maker, makerPk, taker, takerPk);
        _permitLeg(settlement, token, wbtc, maker, makerPk, taker, takerPk);

        (bytes32 refundAgreementId, uint256 refundWbtxAmount) =
            _createRefundCandidate(settlement, token, maker, makerPk);
        _writeRefundCandidate(refundAgreementId, refundWbtxAmount, maker);

        console.log("ok: settlement smoke (fund + ETH + USDC + permit legs + refund-candidate) passed");
        console.log("maker", maker);
        console.log("taker", taker);
    }

    // ------------------------------------------------------------------
    // Step 2: fund the maker with real bridge-minted wBTX (COMMITTEE_V1 proof, same dev signer
    // keys DeployEthereumWBTX's dev mode and SmokeEthereumWBTX.s.sol use), and fund the taker with
    // gas ETH + the mock USDC/WBTC counter-assets.
    // ------------------------------------------------------------------
    function _fundActors(
        EthereumWBTX token,
        EthereumWBTXBridge bridge,
        DevMockUSDC usdc,
        DevMockWBTC wbtc,
        address maker,
        address taker
    ) internal {
        uint64 fundSat = 1_000_000; // 0.01 wBTX-equivalent; enough for the 3 legs + refund below.
        EthereumWBTXBridge.MintParams memory mintParams = EthereumWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(abi.encode("eth-wbtx-settlement-smoke-deposit", block.timestamp, maker)),
            sourceVout: 0,
            to: maker,
            amountSat: fundSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });
        bytes memory mintProof = _committeeProof(bridge.mintDigest(mintParams), 2);

        vm.startBroadcast();
        bridge.mint(mintParams, mintProof);
        (bool okMaker,) = maker.call{ value: 3 ether }("");
        require(okMaker, "settlement smoke: fund maker eth");
        (bool okTaker,) = taker.call{ value: 3 ether }("");
        require(okTaker, "settlement smoke: fund taker eth");
        usdc.mint(taker, 1_000_000e6);
        wbtc.mint(taker, 10e8);
        vm.stopBroadcast();

        require(token.balanceOf(maker) == uint256(fundSat) * SAT_SCALE, "settlement smoke: fund mint balance");
        console.log("ok: maker funded with wBTX (sat)", fundSat);
    }

    // ------------------------------------------------------------------
    // Step 3: upfront createAgreement + fillAgreement with ETH.
    // ------------------------------------------------------------------
    function _ethLeg(
        WBTXSettlement settlement,
        EthereumWBTX token,
        address maker,
        uint256 makerPk,
        address taker,
        uint256 takerPk
    ) internal {
        uint256 wbtxAmount = uint256(300_000) * SAT_SCALE;
        uint256 counterAmount = 1 ether;
        IWBTXSettlement.AgreementTerms memory terms = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: address(0),
            counterAssetRecipient: maker,
            wbtxAmount: wbtxAmount,
            counterAmount: counterAmount,
            expiry: uint64(block.timestamp + 1 days),
            salt: 1,
            metadataHash: keccak256("eth-leg")
        });

        uint256 makerWbtxBefore = token.balanceOf(maker);
        uint256 takerWbtxBefore = token.balanceOf(taker);
        uint256 makerEthBefore = maker.balance;

        vm.startBroadcast(makerPk);
        token.approve(address(settlement), type(uint256).max);
        bytes32 agreementId = settlement.createAgreement(terms);
        vm.stopBroadcast();

        vm.startBroadcast(takerPk);
        settlement.fillAgreement{ value: counterAmount }(agreementId, counterAmount);
        vm.stopBroadcast();

        require(token.balanceOf(maker) == makerWbtxBefore - wbtxAmount, "eth leg: maker wbtx not debited");
        require(token.balanceOf(taker) == takerWbtxBefore + wbtxAmount, "eth leg: wbtx not -> wbtxRecipient");
        require(maker.balance == makerEthBefore + counterAmount, "eth leg: eth not -> counterAssetRecipient");

        console.log("ok: ETH leg settled, agreementId:");
        console.logBytes32(agreementId);
    }

    // ------------------------------------------------------------------
    // Step 4: upfront createAgreement + fill with a USDC mock (SafeERC20 + balance-delta path).
    // ------------------------------------------------------------------
    function _usdcLeg(
        WBTXSettlement settlement,
        EthereumWBTX token,
        DevMockUSDC usdc,
        address maker,
        uint256 makerPk,
        address taker,
        uint256 takerPk
    ) internal {
        uint256 wbtxAmount = uint256(300_000) * SAT_SCALE;
        uint256 counterAmount = 20_000e6;
        IWBTXSettlement.AgreementTerms memory terms = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: address(usdc),
            counterAssetRecipient: maker,
            wbtxAmount: wbtxAmount,
            counterAmount: counterAmount,
            expiry: uint64(block.timestamp + 1 days),
            salt: 2,
            metadataHash: keccak256("usdc-leg")
        });

        uint256 makerWbtxBefore = token.balanceOf(maker);
        uint256 takerWbtxBefore = token.balanceOf(taker);
        uint256 makerUsdcBefore = usdc.balanceOf(maker);
        uint256 takerUsdcBefore = usdc.balanceOf(taker);

        vm.startBroadcast(makerPk);
        bytes32 agreementId = settlement.createAgreement(terms);
        vm.stopBroadcast();

        vm.startBroadcast(takerPk);
        usdc.approve(address(settlement), counterAmount);
        settlement.fillAgreement(agreementId, counterAmount);
        vm.stopBroadcast();

        require(token.balanceOf(maker) == makerWbtxBefore - wbtxAmount, "usdc leg: maker wbtx not debited");
        require(token.balanceOf(taker) == takerWbtxBefore + wbtxAmount, "usdc leg: wbtx not -> wbtxRecipient");
        require(usdc.balanceOf(maker) == makerUsdcBefore + counterAmount, "usdc leg: usdc not -> counterAssetRecipient");
        require(usdc.balanceOf(taker) == takerUsdcBefore - counterAmount, "usdc leg: taker usdc not debited");

        console.log("ok: USDC leg settled, agreementId:");
        console.logBytes32(agreementId);
    }

    // ------------------------------------------------------------------
    // Step 5: fillWithPermit — atomic create+fill from a maker EIP-712 AgreementTerms signature
    // plus a REAL EIP-2612 permit signature authorizing the wBTX pull (counter-asset: WBTC mock).
    // ------------------------------------------------------------------
    function _permitLeg(
        WBTXSettlement settlement,
        EthereumWBTX token,
        DevMockWBTC wbtc,
        address maker,
        uint256 makerPk,
        address taker,
        uint256 takerPk
    ) internal {
        uint256 wbtxAmount = uint256(300_000) * SAT_SCALE;
        uint256 counterAmount = 1e8; // 1 devWBTC unit
        uint256 permitDeadline = block.timestamp + 1 days;

        IWBTXSettlement.AgreementTerms memory terms = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: address(wbtc),
            counterAssetRecipient: maker,
            wbtxAmount: wbtxAmount,
            counterAmount: counterAmount,
            expiry: uint64(block.timestamp + 1 days),
            salt: 3,
            metadataHash: keccak256("permit-leg")
        });

        bytes32 agreementDigest = settlement.agreementDigest(terms);
        (uint8 sigV, bytes32 sigR, bytes32 sigS) = vm.sign(makerPk, agreementDigest);
        bytes memory makerSignature = abi.encodePacked(sigR, sigS, sigV);

        bytes32 permitStructHash = keccak256(
            abi.encode(PERMIT_TYPEHASH, maker, address(settlement), wbtxAmount, token.nonces(maker), permitDeadline)
        );
        bytes32 permitDigest =
            keccak256(abi.encodePacked(bytes1(0x19), bytes1(0x01), token.DOMAIN_SEPARATOR(), permitStructHash));
        (uint8 permitV, bytes32 permitR, bytes32 permitS) = vm.sign(makerPk, permitDigest);

        uint256 makerWbtxBefore = token.balanceOf(maker);
        uint256 takerWbtxBefore = token.balanceOf(taker);
        uint256 makerWbtcBefore = wbtc.balanceOf(maker);
        uint256 takerWbtcBefore = wbtc.balanceOf(taker);

        vm.startBroadcast(takerPk);
        wbtc.approve(address(settlement), counterAmount);
        bytes32 agreementId =
            settlement.fillWithPermit(terms, makerSignature, counterAmount, permitDeadline, permitV, permitR, permitS);
        vm.stopBroadcast();

        require(token.balanceOf(maker) == makerWbtxBefore - wbtxAmount, "permit leg: maker wbtx not debited");
        require(token.balanceOf(taker) == takerWbtxBefore + wbtxAmount, "permit leg: wbtx not -> wbtxRecipient");
        require(
            wbtc.balanceOf(maker) == makerWbtcBefore + counterAmount, "permit leg: wbtc not -> counterAssetRecipient"
        );
        require(wbtc.balanceOf(taker) == takerWbtcBefore - counterAmount, "permit leg: taker wbtc not debited");

        console.log("ok: EIP-2612 permit leg settled, agreementId:");
        console.logBytes32(agreementId);
    }

    // ------------------------------------------------------------------
    // Step 6 (setup half): create a short-expiry agreement that is never filled. The actual
    // refund (after real anvil time travel) is driven by smoke-settlement.sh via `cast send`.
    // ------------------------------------------------------------------
    function _createRefundCandidate(WBTXSettlement settlement, EthereumWBTX token, address maker, uint256 makerPk)
        internal
        returns (bytes32 agreementId, uint256 wbtxAmount)
    {
        wbtxAmount = uint256(100_000) * SAT_SCALE;
        // NOTE: `block.timestamp` here is this script's own LOCAL simulation clock, not the real
        // Anvil node's clock at the moment this createAgreement transaction actually lands
        // on-chain — several prior transactions in this same run are broadcast sequentially first
        // (each mined roughly a block apart under Anvil's `--block-time 1`), plus real wall-clock
        // RPC round-trip latency. A too-tight margin here previously reverted with `ExpiryInPast`
        // by the time this specific tx was actually mined. An hour of headroom comfortably covers
        // both the earlier legs and `smoke-settlement.sh`'s `evm_increaseTime` refund time-travel.
        IWBTXSettlement.AgreementTerms memory terms = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: maker,
            counterparty: address(0),
            counterAsset: address(0),
            counterAssetRecipient: maker,
            wbtxAmount: wbtxAmount,
            counterAmount: 0.5 ether,
            expiry: uint64(block.timestamp + 3600),
            salt: 4,
            metadataHash: keccak256("refund-leg")
        });

        vm.startBroadcast(makerPk);
        // The permit leg's `permit()` call OVERWRITES (does not add to) the maker's allowance to
        // exactly `wbtxAmount`, which the same call's `safeTransferFrom` then fully consumes back
        // to zero — so the `_ethLeg` max-approve no longer covers this createAgreement pull.
        // Re-approve before pulling (this is exactly the kind of real bug this smoke exists to
        // catch: a naive "approve once up front" assumption breaks across an EIP-2612 leg).
        token.approve(address(settlement), type(uint256).max);
        agreementId = settlement.createAgreement(terms);
        vm.stopBroadcast();

        console.log("ok: refund-candidate agreement created, agreementId:");
        console.logBytes32(agreementId);
    }

    function _writeRefundCandidate(bytes32 agreementId, uint256 wbtxAmount, address maker) internal {
        string memory path = vm.envOr(
            "ETH_WBTX_SETTLEMENT_SMOKE_OUT",
            string("simulator/.out/anvil/settlement-smoke/refund-candidate.json")
        );
        string memory root = "refundCandidate";
        vm.serializeBytes32(root, "agreementId", agreementId);
        vm.serializeUint(root, "wbtxAmount", wbtxAmount);
        string memory json = vm.serializeAddress(root, "maker", maker);
        vm.writeJson(json, path);
    }

    /// @dev Mirrors `SmokeEthereumWBTX._proof` exactly: 3 dev COMMITTEE_V1 signers
    ///      (`eth-wbtx-dev-signer-{1,2,3}`), sorted ascending, `n`-of-3 signatures,
    ///      `abi.encode(bytes[] sigs)` proof encoding.
    function _committeeProof(bytes32 digest, uint256 n) internal pure returns (bytes memory) {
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
