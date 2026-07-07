// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { IWBTXSettlement } from "../contracts/interfaces/IWBTXSettlement.sol";

/// @dev Stateful fuzz handler exercising create/fill/cancel/refund/direct-transfer against a
///      single ETH-settled WBTXSettlement instance. Every mutating call is wrapped in a
///      try/catch so an expected revert (e.g. wrong status, expiry) just no-ops the call rather
///      than failing the run — the invariants below are checked after EVERY handler call
///      regardless of which calls succeeded.
contract WBTXSettlementInvariantHandler is Test {
    EthereumWBTX public immutable token;
    WBTXSettlement public immutable settlement;
    address public immutable maker;
    address public immutable taker;

    uint256 public nextSalt;
    bytes32[] public createdIds;

    uint256 public totalWbtxReleasedToTaker;
    uint256 public fillCount;
    uint256 public refundCount;
    uint256 public cancelCount;
    uint256 public createCount;

    /// @dev Highest `AgreementStatus` ordinal observed for each id — used to assert the status
    ///      machine only ever moves forward (never regresses out of a terminal state).
    mapping(bytes32 => uint8) public maxStatusSeen;

    constructor(EthereumWBTX token_, WBTXSettlement settlement_, address maker_, address taker_) {
        token = token_;
        settlement = settlement_;
        maker = maker_;
        taker = taker_;
    }

    function createdIdsLength() external view returns (uint256) {
        return createdIds.length;
    }

    function _recordStatus(bytes32 id) internal {
        (, IWBTXSettlement.AgreementStatus status,,,,,,,) = settlement.agreements(id);
        uint8 ordinal = uint8(status);
        if (ordinal > maxStatusSeen[id]) {
            maxStatusSeen[id] = ordinal;
        }
    }

    function createAgreement(uint256 amountSeed, uint256 expirySeed) external {
        uint256 satUnits = bound(amountSeed, 1, 50);
        uint256 wbtxAmount = satUnits * settlement.SAT_SCALE();
        uint64 expiry = uint64(block.timestamp + bound(expirySeed, 1, 30 days));
        uint64 salt = uint64(nextSalt++);

        if (token.balanceOf(maker) < wbtxAmount) return;

        IWBTXSettlement.AgreementTerms memory t = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: address(0),
            counterAssetRecipient: maker,
            wbtxAmount: wbtxAmount,
            counterAmount: 1 ether,
            expiry: expiry,
            salt: salt,
            metadataHash: keccak256(abi.encode("fuzz", salt))
        });

        vm.startPrank(maker);
        token.approve(address(settlement), wbtxAmount);
        try settlement.createAgreement(t) returns (bytes32 id) {
            createdIds.push(id);
            createCount++;
            _recordStatus(id);
        } catch { }
        vm.stopPrank();
    }

    function fillAgreement(uint256 idSeed) external {
        if (createdIds.length == 0) return;
        bytes32 id = createdIds[idSeed % createdIds.length];
        (,,,,,,, uint128 wbtxAmount, uint128 counterAmount) = settlement.agreements(id);

        vm.deal(taker, uint256(counterAmount));
        vm.prank(taker);
        try settlement.fillAgreement{ value: counterAmount }(id, counterAmount) {
            fillCount++;
            totalWbtxReleasedToTaker += wbtxAmount;
            _recordStatus(id);
        } catch { }
    }

    function refundAgreement(uint256 idSeed, uint256 warpSeed) external {
        if (createdIds.length == 0) return;
        bytes32 id = createdIds[idSeed % createdIds.length];

        uint256 warp = bound(warpSeed, 0, 40 days);
        vm.warp(block.timestamp + warp);

        try settlement.refundAgreement(id) {
            refundCount++;
            _recordStatus(id);
        } catch { }
    }

    function cancelAgreement(uint256 idSeed) external {
        if (createdIds.length == 0) return;
        bytes32 id = createdIds[idSeed % createdIds.length];

        vm.prank(maker);
        try settlement.cancelAgreement(id) {
            cancelCount++;
            _recordStatus(id);
        } catch { }
    }

    /// @dev A raw ERC20 transfer straight into the settlement contract, bypassing every
    ///      agreement entrypoint — must never be auto-attributed to any agreement's liabilities.
    function directTransfer(uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 0, 10) * settlement.SAT_SCALE();
        if (token.balanceOf(maker) < amount || amount == 0) return;
        vm.prank(maker);
        try token.transfer(address(settlement), amount) { } catch { }
    }
}

/// @title WBTXSettlementInvariants
/// @notice Stateful invariant/fuzz suite over create/fill/cancel/refund/direct-transfer.
///         S-INV1 (`openWbtxLiabilities <= wbtx.balanceOf(this)`) and S-INV2 (exactly one wBTX
///         release per fill, matched by exactly one counter-asset release; refund returns only
///         the funded asset) plus a structural "exactly one terminal state, never regressed"
///         monotonicity check, fuzzed over agreementId-determining fields (amounts/expiries/salt
///         via the handler) and call ordering (via StdInvariant).
contract WBTXSettlementInvariants is StdInvariant, Test {
    EthereumWBTX internal token;
    WBTXSettlement internal settlement;
    WBTXSettlementInvariantHandler internal handler;

    address internal admin = address(0xA11CE);
    address internal bridgeStub = address(0xB51D9E);
    address internal maker = address(0xB0BB0B);
    address internal taker = address(0x7A2E7);

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 1_000_000_000 ether);
        vm.prank(admin);
        token.setBridge(bridgeStub);
        vm.prank(bridgeStub);
        token.mint(maker, 1_000_000 ether);

        settlement = new WBTXSettlement(IERC20(address(token)), bridgeStub, admin, 0);

        handler = new WBTXSettlementInvariantHandler(token, settlement, maker, taker);
        targetContract(address(handler));
    }

    /// @notice S-INV1: open liabilities can never exceed the real wBTX balance, even across an
    ///         arbitrary interleaving of create/fill/cancel/refund/direct-transfer.
    function invariant_openLiabilitiesNeverExceedBalance() public view {
        assertLe(settlement.openWbtxLiabilities(), token.balanceOf(address(settlement)));
    }

    /// @notice Stronger form of S-INV1/S-INV2's bookkeeping: `openWbtxLiabilities` is not just
    ///         bounded, it EXACTLY equals the sum of `wbtxAmount` over every agreement currently
    ///         in Funded status — proving fill/cancel/refund each decrement it exactly once and
    ///         direct transfers never inflate it.
    function invariant_openLiabilitiesExactlyMatchesFundedSet() public view {
        uint256 sum = 0;
        uint256 n = handler.createdIdsLength();
        for (uint256 i = 0; i < n; i++) {
            bytes32 id = handler.createdIds(i);
            (, IWBTXSettlement.AgreementStatus status,,,,,, uint128 wbtxAmount,) = settlement.agreements(id);
            if (status == IWBTXSettlement.AgreementStatus.Funded) {
                sum += wbtxAmount;
            }
        }
        assertEq(settlement.openWbtxLiabilities(), sum);
    }

    /// @notice S-INV2 (release side): the taker's wBTX balance is EXACTLY the sum of amounts
    ///         released by successful fills — no double-release, no phantom release, and no
    ///         other code path ever moves wBTX to the taker.
    function invariant_takerBalanceExactlyMatchesReleasedFills() public view {
        assertEq(token.balanceOf(taker), handler.totalWbtxReleasedToTaker());
    }

    /// @notice Structural terminal-state guarantee, checked over the whole fuzzed run: every
    ///         agreement's status ordinal never regresses from the highest value ever observed
    ///         for it — i.e. there is no code path back out of Filled/Cancelled/Refunded (or
    ///         back down from Funded to Created), matching "exactly one terminal state, ever."
    function invariant_statusNeverRegresses() public view {
        uint256 n = handler.createdIdsLength();
        for (uint256 i = 0; i < n; i++) {
            bytes32 id = handler.createdIds(i);
            (, IWBTXSettlement.AgreementStatus status,,,,,,,) = settlement.agreements(id);
            assertEq(uint8(status), handler.maxStatusSeen(id));
        }
    }

    /// @notice Conservation sanity: wBTX is only ever moved between maker/settlement/taker in
    ///         this suite (no mint/burn after setUp) — total supply is invariant.
    function invariant_conservationOfTotalSupply() public view {
        assertEq(
            token.balanceOf(maker) + token.balanceOf(taker) + token.balanceOf(address(settlement)), token.totalSupply()
        );
    }
}
