// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { IWBTXSettlement } from "../contracts/interfaces/IWBTXSettlement.sol";

/// @title WBTXSettlementPermitTest
/// @notice Mode 2 (`fillWithPermit`) test matrix per THREAT-MODEL-PREIMPL.md: atomic
///         None->Filled fill; permit front-run tolerance (atomic-or-revert, taker funds always
///         intact); revoked/insufficient-allowance revert; double-fill / same-salt-collision
///         rejection; stale permit; maker-insufficient-balance.
contract WBTXSettlementPermitTest is Test {
    EthereumWBTX internal wbtxToken;
    WBTXSettlement internal settlement;

    address internal admin = address(0xA11CE);
    address internal bridgeStub = address(0xB51D9E);
    address internal taker = address(0x2222);
    address internal attacker = address(0xBAD1);

    uint256 internal makerPk = 0xA11CE001;
    address internal maker;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    function setUp() public {
        maker = vm.addr(makerPk);

        wbtxToken = new EthereumWBTX(admin, 0, 1_000_000 ether);
        vm.prank(admin);
        wbtxToken.setBridge(bridgeStub);
        vm.prank(bridgeStub);
        wbtxToken.mint(maker, 1_000 ether);

        settlement = new WBTXSettlement(IERC20(address(wbtxToken)), bridgeStub, admin, 0);
        vm.deal(taker, 1_000 ether);
    }

    // ---------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------

    function _terms(uint64 salt) internal view returns (IWBTXSettlement.AgreementTerms memory t) {
        t = IWBTXSettlement.AgreementTerms({
            maker: maker,
            wbtxRecipient: taker,
            counterparty: address(0),
            counterAsset: address(0),
            counterAssetRecipient: maker,
            wbtxAmount: 7e18,
            counterAmount: 3 ether,
            expiry: uint64(block.timestamp + 1 days),
            salt: salt,
            metadataHash: keccak256(abi.encode("permit-deal", salt))
        });
    }

    function _agreementSig(IWBTXSettlement.AgreementTerms memory t) internal view returns (bytes memory) {
        bytes32 digest = settlement.agreementDigest(t);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(makerPk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _permitDigest(address owner, address spender, uint256 value, uint256 nonce, uint256 deadline)
        internal
        view
        returns (bytes32)
    {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonce, deadline));
        return keccak256(abi.encodePacked("\x19\x01", wbtxToken.DOMAIN_SEPARATOR(), structHash));
    }

    function _permitSig(uint256 value, uint256 deadline) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        bytes32 digest = _permitDigest(maker, address(settlement), value, wbtxToken.nonces(maker), deadline);
        (v, r, s) = vm.sign(makerPk, digest);
    }

    function _status(bytes32 id) internal view returns (IWBTXSettlement.AgreementStatus status) {
        (, status,,,,,,,) = settlement.agreements(id);
    }

    // ---------------------------------------------------------------
    // happy path
    // ---------------------------------------------------------------

    function test_permit_fillAtomicNoneToFilled() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(1);
        bytes memory makerSig = _agreementSig(t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        bytes32 idPredicted = settlement.computeAgreementId(t);
        assertEq(uint8(_status(idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));

        uint256 makerWbtxBefore = wbtxToken.balanceOf(maker);
        uint256 makerEthBefore = maker.balance;

        vm.prank(taker);
        bytes32 id = settlement.fillWithPermit{ value: 3 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(id, idPredicted);
        assertEq(uint8(_status(id)), uint8(IWBTXSettlement.AgreementStatus.Filled));
        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
        assertEq(wbtxToken.balanceOf(maker), makerWbtxBefore - t.wbtxAmount);
        assertEq(maker.balance, makerEthBefore + 3 ether);
        assertEq(settlement.openWbtxLiabilities(), 0);
    }

    // ---------------------------------------------------------------
    // permit front-run: atomic-or-revert, and here specifically
    // "front-run succeeds harmlessly" since the attacker can only replay
    // the maker's own valid signature verbatim (cannot forge a different one).
    // ---------------------------------------------------------------

    function test_permit_frontRunReplayedVerbatimStillFillsSuccessfully() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(2);
        bytes memory makerSig = _agreementSig(t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        // Attacker front-runs by submitting the maker's permit signature directly to the
        // token, consuming the EIP-2612 nonce before the real fillWithPermit lands.
        vm.prank(attacker);
        wbtxToken.permit(maker, address(settlement), t.wbtxAmount, deadline, v, r, s);
        assertEq(wbtxToken.allowance(maker, address(settlement)), t.wbtxAmount);

        // The legitimate fill's internal `permit()` call now reverts (nonce already used) but
        // is tolerated (try/catch); `safeTransferFrom` succeeds against the already-sufficient
        // allowance the front-run itself set. Atomic fill still completes correctly.
        vm.prank(taker);
        bytes32 id = settlement.fillWithPermit{ value: 3 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(id)), uint8(IWBTXSettlement.AgreementStatus.Filled));
        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
    }

    function test_permit_frontRunThenSecondFillAttemptReverts_takerFundsIntact() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(3);
        bytes memory makerSig = _agreementSig(t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        uint256 takerEthBefore = taker.balance;
        uint256 makerWbtxBefore = wbtxToken.balanceOf(maker);

        // A second attempt (e.g. a naive relayer retry) at the SAME terms/salt must revert
        // atomically before the taker's second ETH payment is ever pulled — the agreement is
        // already terminal (Filled), so it fails at the very first guard.
        vm.expectRevert(WBTXSettlement.AgreementExists.selector);
        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(taker.balance, takerEthBefore);
        assertEq(wbtxToken.balanceOf(maker), makerWbtxBefore);
    }

    // ---------------------------------------------------------------
    // revoked / insufficient allowance -> atomic revert, taker funds intact
    // ---------------------------------------------------------------

    function test_permit_garbagePermitSignatureReverts_takerFundsIntact() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(4);
        bytes memory makerSig = _agreementSig(t);
        uint256 deadline = block.timestamp + 1 hours;

        // Garbage permit signature: neither authorizes the pull nor is there any pre-existing
        // allowance, so `safeTransferFrom` reverts and the whole atomic fill reverts before the
        // taker's ETH is ever pulled.
        uint256 takerEthBefore = taker.balance;
        bytes32 idPredicted = settlement.computeAgreementId(t);

        vm.expectRevert();
        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(
            t, makerSig, t.counterAmount, deadline, 27, bytes32(uint256(1)), bytes32(uint256(2))
        );

        assertEq(taker.balance, takerEthBefore);
        assertEq(uint8(_status(idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
        assertEq(wbtxToken.balanceOf(taker), 0);
    }

    function test_permit_makerHasNoPriorAllowanceAndPermitOmittedReverts() public {
        // Maker never signed ANY permit for this settlement contract and the caller supplies a
        // signature that does not correspond to a valid permit either — allowance stays zero
        // and the pull must fail atomically.
        IWBTXSettlement.AgreementTerms memory t = _terms(5);
        bytes memory makerSig = _agreementSig(t);
        assertEq(wbtxToken.allowance(maker, address(settlement)), 0);

        vm.expectRevert();
        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(
            t, makerSig, t.counterAmount, block.timestamp + 1 hours, 0, bytes32(0), bytes32(0)
        );

        assertEq(wbtxToken.allowance(maker, address(settlement)), 0);
    }

    // ---------------------------------------------------------------
    // stale permit deadline
    // ---------------------------------------------------------------

    function test_permit_stalePermitDeadlineReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(6);
        bytes memory makerSig = _agreementSig(t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        vm.warp(deadline + 1);
        bytes32 idPredicted = settlement.computeAgreementId(t);

        // The agreement's own `expiry` (block.timestamp + 1 days at terms-construction time,
        // vs. a permit deadline of only +1 hour) is still comfortably in the future here, so
        // this isolates the PERMIT deadline as the failure cause rather than agreement expiry.
        assertGt(t.expiry, deadline + 1);

        vm.expectRevert();
        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }

    // ---------------------------------------------------------------
    // maker insufficient wBTX balance
    // ---------------------------------------------------------------

    function test_permit_makerInsufficientBalanceReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(7);
        t.wbtxAmount = wbtxToken.balanceOf(maker) + 1e18; // more than maker holds
        // Re-derive with an amount the maker cannot cover.
        bytes memory makerSig = _agreementSig(t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        bytes32 idPredicted = settlement.computeAgreementId(t);
        uint256 takerEthBefore = taker.balance;

        vm.expectRevert();
        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(taker.balance, takerEthBefore);
        assertEq(uint8(_status(idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }

    // ---------------------------------------------------------------
    // bad maker signature (not signed by terms.maker)
    // ---------------------------------------------------------------

    function test_permit_wrongMakerSignatureReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(8);
        bytes32 digest = settlement.agreementDigest(t);
        uint256 wrongPk = 0xDEADBEEF;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongPk, digest);
        bytes memory wrongSig = abi.encodePacked(r, s, v);

        uint256 deadline = block.timestamp + 1 hours;
        (uint8 pv, bytes32 pr, bytes32 ps) = _permitSig(t.wbtxAmount, deadline);
        bytes32 idPredicted = settlement.computeAgreementId(t);

        vm.expectRevert(WBTXSettlement.BadSignature.selector);
        vm.prank(taker);
        settlement.fillWithPermit{ value: 3 ether }(t, wrongSig, t.counterAmount, deadline, pv, pr, ps);

        assertEq(uint8(_status(idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }
}
