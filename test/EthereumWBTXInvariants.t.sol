// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXProofVerifier } from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";

contract InvariantVerifier is IEthereumWBTXProofVerifier {
    bytes32 public immutable trustClass;

    constructor(bytes32 trustClass_) {
        trustClass = trustClass_;
    }

    function verifyMint(bytes32, bytes calldata) external pure returns (bool) {
        return true;
    }

    function verifyRedeemFulfillment(bytes32, bytes calldata) external pure returns (bool) {
        return true;
    }

    function proofTrustClass() external view returns (bytes32) {
        return trustClass;
    }
}

contract EthereumWBTXInvariantHandler is Test {
    EthereumWBTX public immutable token;
    EthereumWBTXBridge public immutable bridge;
    address public immutable user;

    uint256 public nextMint;
    uint256[] public redeemIds;

    constructor(EthereumWBTX token_, EthereumWBTXBridge bridge_, address user_) {
        token = token_;
        bridge = bridge_;
        user = user_;
    }

    function mint(uint64 amountSeed) external {
        uint64 amountSat = uint64(bound(amountSeed, 1, 100));
        EthereumWBTXBridge.MintParams memory p = EthereumWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(abi.encode("invariant-mint", nextMint++)),
            sourceVout: 0,
            to: user,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_COMMITTEE()
        });
        bridge.mint(p, "proof");
    }

    /// @notice Second mint lane via EVX_LC so the supply<=backing invariant
    ///         covers both proof modes, not just COMMITTEE_V1.
    function mintEvxLc(uint64 amountSeed) external {
        uint64 amountSat = uint64(bound(amountSeed, 1, 100));
        EthereumWBTXBridge.MintParams memory p = EthereumWBTXBridge.MintParams({
            sourceChainId: bridge.btxChainId(),
            sourceTxid: keccak256(abi.encode("invariant-mint-evxlc", nextMint++)),
            sourceVout: 0,
            to: user,
            amountSat: amountSat,
            expiry: uint64(block.timestamp + 1 days),
            destinationChainId: block.chainid,
            proofMode: bridge.PROOF_MODE_EVX_LC()
        });
        bridge.mint(p, "proof");
    }

    function requestRedeem(uint64 amountSeed) external {
        uint256 balance = token.balanceOf(user);
        if (balance < bridge.SAT_SCALE()) return;
        uint256 maxSat = balance / bridge.SAT_SCALE();
        uint256 amountSat = bound(amountSeed, 1, maxSat);
        uint256 amountWbtx = amountSat * bridge.SAT_SCALE();
        vm.startPrank(user);
        token.approve(address(bridge), amountWbtx);
        // A valid BTX P2MR (witness v2) scriptPubKey: OP_2 (0x52) PUSH32
        // (0x20) + a non-all-zero 32-byte root derived deterministically from
        // the handler's redeem counter so each call still produces a
        // distinct, always-valid destination.
        bytes memory dest =
            abi.encodePacked(bytes1(0x52), bytes1(0x20), keccak256(abi.encode("dest", redeemIds.length)));
        uint256 redeemId = bridge.requestRedeem(amountWbtx, dest);
        vm.stopPrank();
        redeemIds.push(redeemId);
    }

    function fulfillRedeem(uint256 seed) external {
        if (redeemIds.length == 0) return;
        uint256 redeemId = redeemIds[seed % redeemIds.length];
        try bridge.fulfillRedeem(
            redeemId,
            keccak256(abi.encode("invariant-payout", redeemId)),
            0,
            uint64(block.timestamp + 1 days),
            bridge.PROOF_MODE_COMMITTEE(),
            "proof"
        ) { }
            catch { }
    }
}

contract EthereumWBTXInvariants is StdInvariant, Test {
    EthereumWBTX internal token;
    ManualReserveGate internal reserve;
    EthereumWBTXBridge internal bridge;
    EthereumWBTXInvariantHandler internal handler;

    address internal admin = address(0xA11CE);
    address internal user = address(0xB0B);

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        BTXOutpointRegistry registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 30 days);
        InvariantVerifier committeeVerifier = new InvariantVerifier(keccak256("COMMITTEE"));
        InvariantVerifier evxLcVerifier = new InvariantVerifier(keccak256("EVX_VALIDATOR_LC"));
        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), committeeVerifier, reserve, registry, 1, 1001, admin, 0
        );

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(1_000_000 ether);
        bridge.setLimits(0, 1 days, 0, 0, 7 days);
        // Enable the EVX_LC lane too so the handler can mint via both proof
        // modes and the accounting invariants cover both, while preserving
        // constructor/setVerifier trust-class pinning.
        bridge.setVerifier(bridge.PROOF_MODE_EVX_LC(), evxLcVerifier);
        vm.stopPrank();

        handler = new EthereumWBTXInvariantHandler(token, bridge, user);
        targetContract(address(handler));
    }

    function invariant_supplyQueuedPendingNeverExceedBacking() public view {
        assertLe(
            token.totalSupply() + bridge.queuedMintWbtx() + bridge.pendingRedeemWbtx(), reserve.availableBackingWbtx()
        );
    }

    function invariant_bridgeEscrowEqualsPendingRedeems() public view {
        assertEq(token.balanceOf(address(bridge)), bridge.pendingRedeemWbtx());
    }

    function invariant_supplyEqualsKnownBalances() public view {
        assertEq(token.totalSupply(), token.balanceOf(user) + token.balanceOf(address(bridge)));
    }
}
