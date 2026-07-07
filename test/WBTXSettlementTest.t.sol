// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { IWBTXSettlement } from "../contracts/interfaces/IWBTXSettlement.sol";

/// @dev Plain OZ ERC20 counter-asset mock (standard, boolean-returning transfer/transferFrom) —
///      used as the "well-behaved ERC20" baseline (USDC-shaped) throughout this suite.
contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev USDT-shaped mock: a standalone (non-OZ-inheriting) ERC20-ABI-compatible token whose
///      transfer/transferFrom return NOTHING (no `returns (bool)`), matching real mainnet USDT's
///      actual ABI and exercising SafeERC20's "tolerate missing return data" path rather than a
///      naive `require(token.transfer(...))` boolean check. (Solidity disallows narrowing an
///      inherited virtual `returns (bool)` override to no return, so this cannot simply extend
///      OZ's `ERC20` — it reimplements the minimal surface directly, mirroring
///      third_party/solady's `MissingReturnToken` test fixture shape.)
contract MockUSDT {
    string public name = "Tether USD";
    string public symbol = "USDT";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
    }

    function transfer(address to, uint256 amount) public {
        balanceOf[msg.sender] -= amount;
        unchecked {
            balanceOf[to] += amount;
        }
        emit Transfer(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        balanceOf[from] -= amount;
        unchecked {
            balanceOf[to] += amount;
        }
        emit Transfer(from, to, amount);
    }
}

/// @dev WBTC-shaped mock: 8 decimals, otherwise standard ERC20 behavior.
contract MockWBTC is ERC20 {
    constructor() ERC20("Wrapped BTC", "WBTC") { }

    function decimals() public pure override returns (uint8) {
        return 8;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Deflationary/fee-on-transfer mock — every transfer burns `feeBps` of the moved amount,
///      so a recipient always receives strictly less than the nominal amount. Must be rejected
///      by WBTXSettlement's balance-delta accounting on every inbound pull.
contract FeeOnTransferERC20 is ERC20 {
    uint256 public constant BPS = 10_000;
    uint256 public immutable feeBps;

    constructor(uint256 feeBps_) ERC20("Fee Token", "FEE") {
        feeBps = feeBps_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || feeBps == 0) {
            super._update(from, to, value);
            return;
        }
        uint256 fee = (value * feeBps) / BPS;
        if (fee > 0) super._update(from, address(0), fee);
        super._update(from, to, value - fee);
    }
}

/// @title WBTXSettlementTest
/// @notice Upfront-funded mode (createAgreement/fillAgreement/cancelAgreement/refundAgreement)
///         across ETH, standard ERC20 (USDC-shaped), USDT-shaped (bare-return), and WBTC-shaped
///         (8-decimal) counter-assets, per THREAT-MODEL-PREIMPL.md's settlement test matrix.
contract WBTXSettlementTest is Test {
    EthereumWBTX internal wbtxToken;
    WBTXSettlement internal settlement;
    MockUSDC internal usdc;
    MockUSDT internal usdt;
    MockWBTC internal wbtc;

    address internal admin = address(0xA11CE);
    address internal bridgeStub = address(0xB51D9E);
    address internal maker = address(0x1111);
    address internal taker = address(0x2222);
    address internal pauser = address(0xCAFE);
    address internal rescuer = address(0xA55E7);
    address internal stranger = address(0xDEAD);

    uint256 internal constant CAP = 1_000_000 ether;

    function setUp() public {
        wbtxToken = new EthereumWBTX(admin, 0, CAP);
        vm.prank(admin);
        wbtxToken.setBridge(bridgeStub);
        vm.prank(bridgeStub);
        wbtxToken.mint(maker, 1_000 ether);

        settlement = new WBTXSettlement(IERC20(address(wbtxToken)), bridgeStub, admin, 0);
        vm.startPrank(admin);
        settlement.grantRole(settlement.PAUSER_ROLE(), pauser);
        settlement.grantRole(settlement.RESCUER_ROLE(), rescuer);
        vm.stopPrank();

        usdc = new MockUSDC();
        usdt = new MockUSDT();
        wbtc = new MockWBTC();
        usdc.mint(taker, 1_000_000e6);
        usdt.mint(taker, 1_000_000e6);
        wbtc.mint(taker, 1_000e8);
        vm.deal(taker, 1_000 ether);

        vm.startPrank(admin);
        settlement.allowCounterAsset(address(usdc));
        settlement.allowCounterAsset(address(usdt));
        settlement.allowCounterAsset(address(wbtc));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------

    function _terms(address counterAsset, uint256 counterAmount, uint64 salt)
        internal
        view
        returns (IWBTXSettlement.AgreementTerms memory t)
    {
        t = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: counterAsset,
            counterAssetRecipient: maker,
            wbtxAmount: 10e18,
            counterAmount: counterAmount,
            expiry: uint64(block.timestamp + 1 days),
            salt: salt,
            metadataHash: keccak256(abi.encode("deal", salt))
        });
    }

    function _create(IWBTXSettlement.AgreementTerms memory t) internal returns (bytes32 id) {
        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t.wbtxAmount);
        id = settlement.createAgreement(t);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // ETH counter-asset
    // ---------------------------------------------------------------

    function test_upfront_createFillWithETH() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 1);
        bytes32 id = _create(t);

        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
        assertEq(wbtxToken.balanceOf(address(settlement)), t.wbtxAmount);
        assertEq(settlement.openWbtxLiabilities(), t.wbtxAmount);

        uint256 makerEthBefore = maker.balance;
        vm.prank(taker);
        settlement.fillAgreement{ value: 5 ether }(id, 5 ether);

        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
        assertEq(maker.balance, makerEthBefore + 5 ether);
        assertEq(settlement.openWbtxLiabilities(), 0);
        IWBTXSettlement.AgreementStatus statusAfter = _status(id);
        assertEq(uint8(statusAfter), uint8(IWBTXSettlement.AgreementStatus.Filled));
    }

    function test_upfront_cancelBeforeFillReturnsWbtxToMaker() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 2);
        bytes32 id = _create(t);

        uint256 makerBalBefore = wbtxToken.balanceOf(maker);
        vm.prank(maker);
        settlement.cancelAgreement(id);

        assertEq(wbtxToken.balanceOf(maker), makerBalBefore + t.wbtxAmount);
        assertEq(settlement.openWbtxLiabilities(), 0);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Cancelled));
    }

    function test_upfront_refundAfterExpiry() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 3);
        bytes32 id = _create(t);

        vm.warp(t.expiry + 1);
        uint256 makerBalBefore = wbtxToken.balanceOf(maker);
        settlement.refundAgreement(id);

        assertEq(wbtxToken.balanceOf(maker), makerBalBefore + t.wbtxAmount);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Refunded));
    }

    function test_upfront_refundBeforeExpiryReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 4);
        bytes32 id = _create(t);

        vm.expectRevert(WBTXSettlement.NotYetExpired.selector);
        settlement.refundAgreement(id);

        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_upfront_fillAfterRefundReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 5);
        bytes32 id = _create(t);
        vm.warp(t.expiry + 1);
        settlement.refundAgreement(id);

        vm.expectRevert(WBTXSettlement.AgreementClosed.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: 5 ether }(id, 5 ether);

        assertEq(wbtxToken.balanceOf(taker), 0);
    }

    function test_upfront_ethOverpayReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 6);
        bytes32 id = _create(t);

        vm.expectRevert(WBTXSettlement.WrongEthValue.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: 6 ether }(id, 5 ether);

        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_upfront_ethUnderpayReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 7);
        bytes32 id = _create(t);

        vm.expectRevert(WBTXSettlement.WrongEthValue.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: 4 ether }(id, 5 ether);

        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_upfront_strayEthOnErc20FillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(usdc), 100e6, 8);
        bytes32 id = _create(t);

        vm.prank(taker);
        usdc.approve(address(settlement), 100e6);
        vm.expectRevert(WBTXSettlement.UnexpectedEth.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: 1 wei }(id, 100e6);

        assertEq(usdc.balanceOf(address(settlement)), 0);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    // ---------------------------------------------------------------
    // Standard ERC20 (USDC-shaped)
    // ---------------------------------------------------------------

    function test_upfront_createFillWithUSDC() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(usdc), 500e6, 10);
        bytes32 id = _create(t);

        vm.startPrank(taker);
        usdc.approve(address(settlement), 500e6);
        settlement.fillAgreement(id, 500e6);
        vm.stopPrank();

        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
        assertEq(usdc.balanceOf(maker), 500e6);
    }

    // ---------------------------------------------------------------
    // USDT-shaped (bare-return)
    // ---------------------------------------------------------------

    function test_upfront_createFillWithUSDT() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(usdt), 500e6, 11);
        bytes32 id = _create(t);

        vm.startPrank(taker);
        usdt.approve(address(settlement), 500e6);
        settlement.fillAgreement(id, 500e6);
        vm.stopPrank();

        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
        assertEq(usdt.balanceOf(maker), 500e6);
    }

    // ---------------------------------------------------------------
    // WBTC-shaped (8-decimal)
    // ---------------------------------------------------------------

    function test_upfront_createFillWithWBTC() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(wbtc), 1e8, 12);
        bytes32 id = _create(t);

        vm.startPrank(taker);
        wbtc.approve(address(settlement), 1e8);
        settlement.fillAgreement(id, 1e8);
        vm.stopPrank();

        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
        assertEq(wbtc.balanceOf(maker), 1e8);
    }

    // ---------------------------------------------------------------
    // Fee-on-transfer rejection
    // ---------------------------------------------------------------

    function test_upfront_feeOnTransferCounterAssetRejected_stateUnchanged() public {
        FeeOnTransferERC20 fee = new FeeOnTransferERC20(500); // 5%
        fee.mint(taker, 1_000e18);
        vm.prank(admin);
        settlement.allowCounterAsset(address(fee));

        IWBTXSettlement.AgreementTerms memory t = _terms(address(fee), 100e18, 13);
        bytes32 id = _create(t);

        vm.startPrank(taker);
        fee.approve(address(settlement), 100e18);
        vm.expectRevert(WBTXSettlement.FeeOnTransferDetected.selector);
        settlement.fillAgreement(id, 100e18);
        vm.stopPrank();

        assertEq(fee.balanceOf(address(settlement)), 0);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_upfront_feeOnTransferWbtxRejectedAtCreate_stateUnchanged() public {
        // A "wBTX" that itself skims a fee must not be creatable as escrow at all — the
        // balance-delta check on the create-time pull rejects it before any storage write.
        FeeOnTransferERC20 feeWbtx = new FeeOnTransferERC20(300);
        feeWbtx.mint(maker, 1_000e18);
        WBTXSettlement badSettlement = new WBTXSettlement(IERC20(address(feeWbtx)), bridgeStub, admin, 0);

        IWBTXSettlement.AgreementTerms memory t = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: address(0),
            counterAssetRecipient: maker,
            wbtxAmount: 10e10,
            counterAmount: 1 ether,
            expiry: uint64(block.timestamp + 1 days),
            salt: 99,
            metadataHash: bytes32(0)
        });

        vm.startPrank(maker);
        feeWbtx.approve(address(badSettlement), t.wbtxAmount);
        vm.expectRevert(WBTXSettlement.FeeOnTransferDetected.selector);
        badSettlement.createAgreement(t);
        vm.stopPrank();

        assertEq(badSettlement.openWbtxLiabilities(), 0);
    }

    // ---------------------------------------------------------------
    // Duplicate / distinctness / counterparty / allowlist
    // ---------------------------------------------------------------

    function test_upfront_duplicateAgreementReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 20);
        _create(t);

        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t.wbtxAmount);
        vm.expectRevert(WBTXSettlement.AgreementExists.selector);
        settlement.createAgreement(t);
        vm.stopPrank();
    }

    function test_agreementId_distinctForDifferentSalt() public {
        IWBTXSettlement.AgreementTerms memory t1 = _terms(address(0), 5 ether, 21);
        IWBTXSettlement.AgreementTerms memory t2 = _terms(address(0), 5 ether, 22);
        assertTrue(settlement.computeAgreementId(t1) != settlement.computeAgreementId(t2));
    }

    function test_upfront_wrongCounterpartyReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 23);
        t.counterparty = taker;
        bytes32 id = _create(t);

        vm.deal(stranger, 10 ether);
        vm.expectRevert(WBTXSettlement.NotCounterparty.selector);
        vm.prank(stranger);
        settlement.fillAgreement{ value: 5 ether }(id, 5 ether);

        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_upfront_unsupportedAssetReverts_stateUnchanged() public {
        MockUSDC notAllowed = new MockUSDC();
        IWBTXSettlement.AgreementTerms memory t = _terms(address(notAllowed), 5e6, 24);

        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t.wbtxAmount);
        vm.expectRevert(WBTXSettlement.CounterAssetNotAllowed.selector);
        settlement.createAgreement(t);
        vm.stopPrank();
    }

    function test_upfront_nonSatoshiAlignedReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 25);
        t.wbtxAmount = 10e18 + 1;

        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t.wbtxAmount);
        vm.expectRevert(WBTXSettlement.NotSatoshiAligned.selector);
        settlement.createAgreement(t);
        vm.stopPrank();
    }

    function test_upfront_expiryInPastReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 26);
        t.expiry = uint64(block.timestamp);

        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t.wbtxAmount);
        vm.expectRevert(WBTXSettlement.ExpiryInPast.selector);
        settlement.createAgreement(t);
        vm.stopPrank();
    }

    function test_upfront_createByNonMakerReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 27);

        vm.prank(stranger);
        vm.expectRevert(WBTXSettlement.NotMaker.selector);
        settlement.createAgreement(t);
    }

    function test_upfront_cancelByNonMakerReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 28);
        bytes32 id = _create(t);

        vm.prank(stranger);
        vm.expectRevert(WBTXSettlement.NotMaker.selector);
        settlement.cancelAgreement(id);

        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    // ---------------------------------------------------------------
    // Pause scope
    // ---------------------------------------------------------------

    function test_pause_createsPausedBlocksCreateButNotRefund() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 30);
        bytes32 id = _create(t);

        vm.prank(pauser);
        settlement.setCreatesPaused(true);

        IWBTXSettlement.AgreementTerms memory t2 = _terms(address(0), 5 ether, 31);
        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t2.wbtxAmount);
        vm.expectRevert(WBTXSettlement.CreatesPaused.selector);
        settlement.createAgreement(t2);
        vm.stopPrank();

        vm.warp(t.expiry + 1);
        settlement.refundAgreement(id);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Refunded));
    }

    function test_pause_fillsPausedNeverBlocksRefundOrCancel() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 32);
        bytes32 id = _create(t);
        IWBTXSettlement.AgreementTerms memory t2 = _terms(address(0), 5 ether, 33);
        bytes32 id2 = _create(t2);

        vm.prank(pauser);
        settlement.setFillsPaused(true);

        vm.expectRevert(WBTXSettlement.FillsPaused.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: 5 ether }(id, 5 ether);

        vm.prank(maker);
        settlement.cancelAgreement(id2);
        IWBTXSettlement.AgreementStatus status2 = _status(id2);
        assertEq(uint8(status2), uint8(IWBTXSettlement.AgreementStatus.Cancelled));

        vm.warp(t.expiry + 1);
        settlement.refundAgreement(id);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Refunded));
    }

    function test_pause_noAdminRoleCanBlockRefund() public {
        // Even the PAUSER_ROLE holder has no path to pause refund/cancel — there is no such
        // function on the contract at all. This test documents that structurally: the only
        // pause flags are createsPaused/fillsPaused and neither gates refundAgreement.
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 34);
        bytes32 id = _create(t);

        vm.startPrank(pauser);
        settlement.setCreatesPaused(true);
        settlement.setFillsPaused(true);
        vm.stopPrank();

        vm.warp(t.expiry + 1);
        settlement.refundAgreement(id);
        IWBTXSettlement.AgreementStatus status = _status(id);
        assertEq(uint8(status), uint8(IWBTXSettlement.AgreementStatus.Refunded));
    }

    // ---------------------------------------------------------------
    // Direct transfer / role sweep
    // ---------------------------------------------------------------

    function test_directTransferCreatesNoCreditAndIsSweepable() public {
        vm.prank(bridgeStub);
        wbtxToken.mint(address(this), 3e18);
        wbtxToken.transfer(address(settlement), 3e18);

        assertEq(settlement.openWbtxLiabilities(), 0);
        assertEq(wbtxToken.balanceOf(address(settlement)), 3e18);

        vm.prank(rescuer);
        settlement.sweepUnassigned(stranger, 3e18);
        assertEq(wbtxToken.balanceOf(stranger), 3e18);
    }

    function test_sweepCannotTouchEscrowedLiabilities_reverts() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(address(0), 5 ether, 40);
        _create(t);

        vm.prank(rescuer);
        vm.expectRevert(WBTXSettlement.InsufficientUnassignedBalance.selector);
        settlement.sweepUnassigned(stranger, 1);
    }

    function test_roleSweep_allowCounterAssetRequiresAdmin() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, settlement.DEFAULT_ADMIN_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        settlement.allowCounterAsset(address(0x1234));
    }

    function test_roleSweep_pauserRequired() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, settlement.PAUSER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        settlement.setCreatesPaused(true);
    }

    function test_roleSweep_rescuerRequired() public {
        bytes memory expected = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, settlement.RESCUER_ROLE()
        );
        vm.prank(stranger);
        vm.expectRevert(expected);
        settlement.sweepUnassigned(stranger, 1);
    }

    // NOTE: BTX-origin mode (createBtxOriginAgreement / creditBtxOriginFunding) is DEFERRED to
    // v2 and has NO entrypoint in this contract (threat-model S-14 fund-theft surface). A stray
    // wBTX transfer into the contract creates no agreement credit and is sweepable — see
    // `test_directTransferCreatesNoCreditAndIsSweepable` above.

    // ---------------------------------------------------------------
    // internal read helper (destructure the public mapping getter's tuple)
    // ---------------------------------------------------------------

    function _status(bytes32 id) internal view returns (IWBTXSettlement.AgreementStatus status) {
        (, status,,,,,,,) = settlement.agreements(id);
    }
}
