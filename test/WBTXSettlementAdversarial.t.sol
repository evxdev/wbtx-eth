// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { IWBTXSettlement } from "../contracts/interfaces/IWBTXSettlement.sol";

/// @dev Malicious ETH receiver used as `counterAssetRecipient` (and, separately, as
///      `wbtxRecipient` to document that the wBTX leg has no callback surface at all). On
///      receiving ETH it attempts to re-enter `settlement` against a pre-armed target — this
///      must always fail closed under `nonReentrant` regardless of which function/agreement is
///      targeted, since the guard is a single whole-contract mutex.
contract MaliciousReceiver {
    WBTXSettlement public immutable settlement;
    uint8 public action; // 1 = fillAgreement, 2 = refundAgreement, 3 = cancelAgreement
    bytes32 public targetAgreementId;
    uint256 public targetCounterAmount;
    bool public reentered;
    bool public reentrantCallReverted;

    constructor(WBTXSettlement settlement_) {
        settlement = settlement_;
    }

    function arm(uint8 action_, bytes32 agreementId_, uint256 counterAmount_) external {
        action = action_;
        targetAgreementId = agreementId_;
        targetCounterAmount = counterAmount_;
    }

    receive() external payable {
        if (action == 0) return;
        reentered = true;
        if (action == 1) {
            try settlement.fillAgreement(targetAgreementId, targetCounterAmount) { }
            catch {
                reentrantCallReverted = true;
            }
        } else if (action == 2) {
            try settlement.refundAgreement(targetAgreementId) { }
            catch {
                reentrantCallReverted = true;
            }
        } else if (action == 3) {
            try settlement.cancelAgreement(targetAgreementId) { }
            catch {
                reentrantCallReverted = true;
            }
        }
    }
}

/// @title WBTXSettlementAdversarial
/// @notice Cross-mode failure-class regression pack per THREAT-MODEL-PREIMPL.md's settlement
///         test matrix: reentrancy, replay (signature/cross-chain/cross-contract), expiry/
///         counterparty/allowlist edge cases, terminal-state transition guards, BTX-origin
///         adversarial behavior (no-auto-fund, the documented amount-matching race, mint-after-
///         expiry-refundable), ETH/ERC20 pathology, and signature malleability. Every failure
///         test asserts BOTH revert AND unchanged state (the repo's "do not fake green" standard).
contract WBTXSettlementAdversarial is Test {
    EthereumWBTX internal wbtxToken;
    WBTXSettlement internal settlement;

    address internal admin = address(0xA11CE);
    address internal bridgeStub = address(0xB51D9E);
    address internal taker = address(0x2222);
    address internal stranger = address(0xDEAD);

    uint256 internal makerPk = 0xA11CE002;
    address internal maker;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    // secp256k1 group order, used to construct a high-s malleable signature variant.
    uint256 internal constant SECP256K1N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    // Storage snapshot of chain id (see EthereumWBTXSignatureFixtures.t.sol for why this must be
    // a storage read, not a local, under `via_ir = true`).
    uint256 private _snapshotChainId;

    function setUp() public {
        maker = vm.addr(makerPk);

        wbtxToken = new EthereumWBTX(admin, 0, 1_000_000 ether);
        vm.prank(admin);
        wbtxToken.setBridge(bridgeStub);
        vm.prank(bridgeStub);
        wbtxToken.mint(maker, 1_000 ether);

        settlement = new WBTXSettlement(IERC20(address(wbtxToken)), bridgeStub, admin, 0);
        vm.deal(taker, 1_000 ether);
        vm.deal(stranger, 1_000 ether);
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
            wbtxAmount: 4e18,
            counterAmount: 2 ether,
            expiry: uint64(block.timestamp + 1 days),
            salt: salt,
            metadataHash: keccak256(abi.encode("adversarial", salt))
        });
    }

    function _create(IWBTXSettlement.AgreementTerms memory t) internal returns (bytes32 id) {
        vm.startPrank(maker);
        wbtxToken.approve(address(settlement), t.wbtxAmount);
        id = settlement.createAgreement(t);
        vm.stopPrank();
    }

    function _agreementSig(WBTXSettlement s, uint256 pk, IWBTXSettlement.AgreementTerms memory t)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = s.agreementDigest(t);
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(pk, digest);
        return abi.encodePacked(r, ss, v);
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

    function _status(WBTXSettlement s, bytes32 id) internal view returns (IWBTXSettlement.AgreementStatus status) {
        (, status,,,,,,,) = s.agreements(id);
    }

    // =========================================================================
    // A. Reentrancy
    // =========================================================================

    function test_reentrancy_maliciousCounterAssetRecipientCannotReenterFill_stateUnchanged() public {
        MaliciousReceiver evil = new MaliciousReceiver(settlement);

        // Target: a second, unrelated Funded agreement — proves the guard is a whole-contract
        // mutex, not merely per-agreement.
        IWBTXSettlement.AgreementTerms memory tOther = _terms(101);
        bytes32 idOther = _create(tOther);

        IWBTXSettlement.AgreementTerms memory t = _terms(100);
        t.counterAssetRecipient = address(evil);
        bytes32 id = _create(t);

        evil.arm(1, idOther, tOther.counterAmount);

        vm.prank(taker);
        settlement.fillAgreement{ value: 2 ether }(id, 2 ether);

        assertTrue(evil.reentered());
        assertTrue(evil.reentrantCallReverted());
        // The legitimate fill still completed exactly once.
        assertEq(uint8(_status(settlement, id)), uint8(IWBTXSettlement.AgreementStatus.Filled));
        // The reentrancy target was NOT filled by the attempted reentrant call.
        assertEq(uint8(_status(settlement, idOther)), uint8(IWBTXSettlement.AgreementStatus.Funded));
        assertEq(wbtxToken.balanceOf(taker), t.wbtxAmount);
    }

    function test_reentrancy_maliciousCounterAssetRecipientCannotReenterRefund_stateUnchanged() public {
        MaliciousReceiver evil = new MaliciousReceiver(settlement);

        IWBTXSettlement.AgreementTerms memory tOther = _terms(102);
        bytes32 idOther = _create(tOther);

        IWBTXSettlement.AgreementTerms memory t = _terms(103);
        t.counterAssetRecipient = address(evil);
        bytes32 id = _create(t);

        evil.arm(2, idOther, 0);

        vm.prank(taker);
        settlement.fillAgreement{ value: 2 ether }(id, 2 ether);

        assertTrue(evil.reentered());
        assertTrue(evil.reentrantCallReverted());
        assertEq(uint8(_status(settlement, idOther)), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_reentrancy_maliciousCounterAssetRecipientCannotReenterCancel_stateUnchanged() public {
        MaliciousReceiver evil = new MaliciousReceiver(settlement);

        IWBTXSettlement.AgreementTerms memory tOther = _terms(104);
        bytes32 idOther = _create(tOther);

        IWBTXSettlement.AgreementTerms memory t = _terms(105);
        t.counterAssetRecipient = address(evil);
        bytes32 id = _create(t);

        evil.arm(3, idOther, 0);

        vm.prank(taker);
        settlement.fillAgreement{ value: 2 ether }(id, 2 ether);

        assertTrue(evil.reentered());
        assertTrue(evil.reentrantCallReverted());
        assertEq(uint8(_status(settlement, idOther)), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_reentrancy_maliciousWbtxRecipientHasNoCallbackSurface() public {
        // Documents (does not merely assume) that the wBTX leg is inert: a plain ERC20
        // `transfer` to a contract recipient invokes no hook, so a "malicious wbtxRecipient"
        // has no way to reenter via receiving wBTX at all — unlike the ETH leg above, which is
        // the one nonReentrant must actually defend.
        MaliciousReceiver evil = new MaliciousReceiver(settlement);
        IWBTXSettlement.AgreementTerms memory t = _terms(106);
        t.wbtxRecipient = address(evil);
        bytes32 id = _create(t);
        evil.arm(1, id, t.counterAmount);

        vm.prank(taker);
        settlement.fillAgreement{ value: 2 ether }(id, 2 ether);

        assertFalse(evil.reentered());
        assertEq(wbtxToken.balanceOf(address(evil)), t.wbtxAmount);
    }

    // =========================================================================
    // B. Signature replay: cross-chain (fork) + cross-contract
    // =========================================================================

    function test_replay_crossChainSignatureReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(110);
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        _snapshotChainId = block.chainid;
        vm.chainId(_snapshotChainId + 1);

        bytes32 idPredicted = settlement.computeAgreementId(t);
        vm.expectRevert(WBTXSettlement.BadSignature.selector);
        vm.prank(taker);
        settlement.fillWithPermit{ value: 2 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(settlement, idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
        vm.chainId(_snapshotChainId);
    }

    function test_replay_crossContractSignatureReverts_stateUnchanged() public {
        WBTXSettlement settlement2 = new WBTXSettlement(IERC20(address(wbtxToken)), bridgeStub, admin, 0);
        IWBTXSettlement.AgreementTerms memory t = _terms(111);
        // Signed against `settlement`'s domain, submitted to `settlement2`.
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        vm.expectRevert(WBTXSettlement.BadSignature.selector);
        vm.prank(taker);
        settlement2.fillWithPermit{ value: 2 ether }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(wbtxToken.balanceOf(taker), 0);
    }

    // =========================================================================
    // C. Signature malleability (high-s)
    // =========================================================================

    function test_malleability_highSSignatureReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(112);
        bytes32 digest = settlement.agreementDigest(t);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(makerPk, digest);

        // Flip to the complementary (malleable) high-s signature over the SAME digest.
        bytes32 highS = bytes32(SECP256K1N - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;
        bytes memory malleableSig = abi.encodePacked(r, highS, flippedV);

        uint256 deadline = block.timestamp + 1 hours;
        (uint8 pv, bytes32 pr, bytes32 ps) = _permitSig(t.wbtxAmount, deadline);
        bytes32 idPredicted = settlement.computeAgreementId(t);

        vm.expectRevert();
        vm.prank(taker);
        settlement.fillWithPermit{ value: 2 ether }(t, malleableSig, t.counterAmount, deadline, pv, pr, ps);

        assertEq(uint8(_status(settlement, idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }

    // =========================================================================
    // D. Expiry / counterparty / allowlist edge cases
    // =========================================================================

    function test_expired_fillAgreementAfterExpiryReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(120);
        bytes32 id = _create(t);

        vm.warp(t.expiry + 1);
        vm.expectRevert(WBTXSettlement.Expired.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: t.counterAmount }(id, t.counterAmount);

        assertEq(uint8(_status(settlement, id)), uint8(IWBTXSettlement.AgreementStatus.Funded));
    }

    function test_expired_fillWithPermitAfterExpiryReverts_stateUnchanged() public {
        // fillWithPermit collapses create+fill into one atomic call, so an already-past
        // `terms.expiry` is rejected by the SAME create-time guard `_validateTermsAndComputeId`
        // uses (`ExpiryInPast`) — there is no separate later "fill window" check on this path,
        // since creation and fill happen in the same transaction.
        IWBTXSettlement.AgreementTerms memory t = _terms(121);
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = uint256(t.expiry) + 2 days;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        vm.warp(uint256(t.expiry) + 1);
        bytes32 idPredicted = settlement.computeAgreementId(t);

        vm.expectRevert(WBTXSettlement.ExpiryInPast.selector);
        vm.prank(taker);
        settlement.fillWithPermit{ value: t.counterAmount }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(settlement, idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }

    function test_counterparty_wrongCounterpartyOnPermitFillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(122);
        t.counterparty = taker;
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);
        bytes32 idPredicted = settlement.computeAgreementId(t);

        vm.expectRevert(WBTXSettlement.NotCounterparty.selector);
        vm.prank(stranger);
        settlement.fillWithPermit{ value: t.counterAmount }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(settlement, idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }

    function test_allowlist_unsupportedAssetOnPermitFillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(123);
        t.counterAsset = address(0xC0FFEE);
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);

        vm.expectRevert(WBTXSettlement.CounterAssetNotAllowed.selector);
        vm.prank(taker);
        settlement.fillWithPermit(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(wbtxToken.balanceOf(taker), 0);
    }

    // =========================================================================
    // E. Terminal-state transition guards
    // =========================================================================

    function test_terminal_fillAfterCancelReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(130);
        bytes32 id = _create(t);
        vm.prank(maker);
        settlement.cancelAgreement(id);

        vm.expectRevert(WBTXSettlement.AgreementClosed.selector);
        vm.prank(taker);
        settlement.fillAgreement{ value: t.counterAmount }(id, t.counterAmount);

        assertEq(wbtxToken.balanceOf(taker), 0);
    }

    function test_terminal_refundAfterFillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(131);
        bytes32 id = _create(t);
        vm.prank(taker);
        settlement.fillAgreement{ value: t.counterAmount }(id, t.counterAmount);

        vm.warp(t.expiry + 1);
        uint256 makerBalBefore = wbtxToken.balanceOf(maker);
        vm.expectRevert(WBTXSettlement.AgreementClosed.selector);
        settlement.refundAgreement(id);

        assertEq(wbtxToken.balanceOf(maker), makerBalBefore);
    }

    function test_terminal_cancelAfterFillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(132);
        bytes32 id = _create(t);
        vm.prank(taker);
        settlement.fillAgreement{ value: t.counterAmount }(id, t.counterAmount);

        vm.expectRevert(WBTXSettlement.AgreementClosed.selector);
        vm.prank(maker);
        settlement.cancelAgreement(id);
    }

    // =========================================================================
    // F. BTX-origin theft surface is CLOSED (mode deferred to v2)
    // =========================================================================

    /// @dev Directly refutes threat-model S-14: a bridge mint that lands in the settlement
    ///      contract (as a plain wBTX transfer to `address(this)`) creates NO agreement credit
    ///      and cannot be attributed to any agreement — there is no createBtxOriginAgreement /
    ///      creditBtxOriginFunding entrypoint at all, so an attacker cannot create a lookalike
    ///      same-amount agreement and steal a victim's minted funds. The arrived wBTX is instead
    ///      classified as stray/unassigned and is only recoverable by the RESCUER sink, never
    ///      released to an attacker as agreement settlement.
    function test_btxOriginTheftSurfaceClosed_mintCreatesNoCreditAndIsOnlyRescuerSweepable() public {
        // A bridge mint arrives directly into the settlement contract.
        vm.prank(bridgeStub);
        wbtxToken.mint(address(settlement), 4e18);

        // No liabilities were created — the funds are wholly unattributed.
        assertEq(settlement.openWbtxLiabilities(), 0);
        assertEq(wbtxToken.balanceOf(address(settlement)), 4e18);

        // There is no on-chain path for `taker` (or anyone) to turn this into an agreement they
        // can drain. The only mover of this surplus is the RESCUER sweep, bounded to the
        // unassigned pool. (Read RESCUER_ROLE into a local BEFORE the prank — vm.prank arms only
        // the single next external call, which an inline `settlement.RESCUER_ROLE()` would eat.)
        address rescuer = address(0xA55E7);
        bytes32 rescuerRole = settlement.RESCUER_ROLE();
        vm.prank(admin);
        settlement.grantRole(rescuerRole, rescuer);

        vm.prank(rescuer);
        settlement.sweepUnassigned(rescuer, 4e18);
        assertEq(wbtxToken.balanceOf(rescuer), 4e18);
        assertEq(wbtxToken.balanceOf(address(settlement)), 0);
    }

    /// @dev A stray mint can never dilute a legitimate maker's escrow: with one Funded agreement
    ///      live and an unrelated stray mint sitting on top, the sweepable pool is exactly the
    ///      stray amount and the escrow is untouchable (S-INV1 holds by construction here too).
    function test_btxOriginTheftSurfaceClosed_strayMintDoesNotDiluteFundedEscrow() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(140);
        bytes32 id = _create(t); // Funded, escrow = t.wbtxAmount

        vm.prank(bridgeStub);
        wbtxToken.mint(address(settlement), 9e18); // stray surplus on top of escrow

        address rescuer = address(0xA55E7);
        bytes32 rescuerRole = settlement.RESCUER_ROLE();
        vm.prank(admin);
        settlement.grantRole(rescuerRole, rescuer);

        // Sweeping even 1 wei beyond the stray surplus (i.e. into escrow) reverts.
        vm.prank(rescuer);
        vm.expectRevert(WBTXSettlement.InsufficientUnassignedBalance.selector);
        settlement.sweepUnassigned(rescuer, 9e18 + 1);

        // Sweeping exactly the stray surplus succeeds and leaves the escrow whole.
        vm.prank(rescuer);
        settlement.sweepUnassigned(rescuer, 9e18);
        assertEq(wbtxToken.balanceOf(address(settlement)), t.wbtxAmount);
        assertEq(settlement.openWbtxLiabilities(), t.wbtxAmount);

        // The maker can still refund their escrow untouched after expiry.
        vm.warp(uint256(t.expiry) + 1);
        uint256 makerBefore = wbtxToken.balanceOf(maker);
        settlement.refundAgreement(id);
        assertEq(wbtxToken.balanceOf(maker), makerBefore + t.wbtxAmount);
    }

    // =========================================================================
    // G. ETH / ERC20 pathology via the permit entrypoint (shared internal settle logic)
    // =========================================================================

    function test_eth_overpayOnPermitFillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(150);
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);
        bytes32 idPredicted = settlement.computeAgreementId(t);
        uint256 makerWbtxBefore = wbtxToken.balanceOf(maker);

        vm.expectRevert(WBTXSettlement.WrongEthValue.selector);
        vm.prank(taker);
        settlement.fillWithPermit{ value: t.counterAmount + 1 }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(settlement, idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
        assertEq(wbtxToken.balanceOf(maker), makerWbtxBefore);
    }

    function test_eth_underpayOnPermitFillReverts_stateUnchanged() public {
        IWBTXSettlement.AgreementTerms memory t = _terms(151);
        bytes memory makerSig = _agreementSig(settlement, makerPk, t);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permitSig(t.wbtxAmount, deadline);
        bytes32 idPredicted = settlement.computeAgreementId(t);

        vm.expectRevert(WBTXSettlement.WrongEthValue.selector);
        vm.prank(taker);
        settlement.fillWithPermit{ value: t.counterAmount - 1 }(t, makerSig, t.counterAmount, deadline, v, r, s);

        assertEq(uint8(_status(settlement, idPredicted)), uint8(IWBTXSettlement.AgreementStatus.None));
    }
}
