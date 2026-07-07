// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {EthereumWBTX} from "../contracts/EthereumWBTX.sol";

/// @dev Minimal foreign ERC-20 used to prove `rescueERC20` only ever moves a
///      token OTHER than the wrapper itself.
contract MockForeignERC20 is ERC20 {
    constructor() ERC20("Mock", "MOCK") {
        _mint(msg.sender, 1_000_000 ether);
    }
}

/// @title EthereumWBTXSignatureFixtures
/// @notice ETH-WBTX-R10: ERC-20 integration and signature-replay fixtures for
///         EthereumWBTX — permit (EIP-2612), transfer/receive authorization
///         (EIP-3009 shape), allowance/router integration, issuance pause
///         scope, rescue boundary, and mint/burn role lockdown.
contract EthereumWBTXSignatureFixtures is Test {
    EthereumWBTX internal token;
    EthereumWBTX internal otherToken;

    address internal admin = address(0xA11CE);
    address internal bridge = address(0xB);
    address internal pauser = address(0xCAFE);
    address internal unpauser = address(0xDAD);
    address internal rescuer = address(0xA55E7);
    address internal alice = address(0x111);
    address internal bob = address(0x222);

    uint256 internal constant CAP = 1000 ether;

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    // Storage (not stack/memory) snapshot of the chain id captured before a
    // `vm.chainId` mutation. This is deliberately a state variable: under the
    // package's `via_ir = true` profile, solc's IR optimizer treats a plain
    // local copy of `block.chainid` as re-derivable from the live `chainid()`
    // opcode and will re-evaluate it after an intervening `vm.chainId` cheat
    // call, silently returning the NEW chain id instead of the snapshotted
    // one. Routing the snapshot through an SLOAD sidesteps that hoisting.
    uint256 private _snapshotChainId;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, CAP);
        otherToken = new EthereumWBTX(admin, 0, CAP);
        vm.startPrank(admin);
        token.setBridge(bridge);
        otherToken.setBridge(bridge);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        token.grantRole(token.UNPAUSER_ROLE(), unpauser);
        token.grantRole(token.RESCUER_ROLE(), rescuer);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // permit (EIP-2612)
    // ---------------------------------------------------------------

    function test_permitValidWorks() public {
        uint256 pk = 0xA11CE1;
        address owner = vm.addr(pk);
        uint256 deadline = block.timestamp + 1 days;
        bytes32 digest = _permitDigest(token, owner, bob, 5 ether, token.nonces(owner), deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        token.permit(owner, bob, 5 ether, deadline, v, r, s);

        assertEq(token.allowance(owner, bob), 5 ether);
        assertEq(token.nonces(owner), 1);
    }

    function test_permitReplaySameSignatureReverts_stateUnchanged() public {
        uint256 pk = 0xA11CE2;
        address owner = vm.addr(pk);
        uint256 deadline = block.timestamp + 1 days;
        bytes32 digest = _permitDigest(token, owner, bob, 5 ether, token.nonces(owner), deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        token.permit(owner, bob, 5 ether, deadline, v, r, s);
        uint256 allowanceAfterFirst = token.allowance(owner, bob);
        uint256 nonceAfterFirst = token.nonces(owner);

        vm.expectRevert();
        token.permit(owner, bob, 5 ether, deadline, v, r, s);

        assertEq(token.allowance(owner, bob), allowanceAfterFirst);
        assertEq(token.nonces(owner), nonceAfterFirst);
    }

    function test_permitSignedForDifferentTokenAddressFails_stateUnchanged() public {
        uint256 pk = 0xA11CE3;
        address owner = vm.addr(pk);
        uint256 deadline = block.timestamp + 1 days;
        // Domain-bound to `otherToken`, submitted against `token`.
        bytes32 digest = _permitDigest(otherToken, owner, bob, 5 ether, token.nonces(owner), deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.expectRevert();
        token.permit(owner, bob, 5 ether, deadline, v, r, s);

        assertEq(token.allowance(owner, bob), 0);
        assertEq(token.nonces(owner), 0);

        // The same signature is valid against the token it was actually bound to.
        otherToken.permit(owner, bob, 5 ether, deadline, v, r, s);
        assertEq(otherToken.allowance(owner, bob), 5 ether);
    }

    function test_permitFailsAfterChainIdChangeAndWorksAgainWhenRestored() public {
        uint256 pk = 0xA11CE4;
        address owner = vm.addr(pk);
        uint256 deadline = block.timestamp + 1 days;
        _snapshotChainId = block.chainid;

        bytes32 digest = _permitDigest(token, owner, bob, 5 ether, token.nonces(owner), deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.chainId(_snapshotChainId + 1);
        vm.expectRevert();
        token.permit(owner, bob, 5 ether, deadline, v, r, s);
        assertEq(token.allowance(owner, bob), 0);
        assertEq(token.nonces(owner), 0);

        // OZ's EIP712 domain separator is dynamic: it rebuilds from
        // `block.chainid`/`address(this)` rather than trusting a stale cache,
        // so restoring the original chain id makes the original signature
        // valid again.
        vm.chainId(_snapshotChainId);
        token.permit(owner, bob, 5 ether, deadline, v, r, s);
        assertEq(token.allowance(owner, bob), 5 ether);
        assertEq(token.nonces(owner), 1);
    }

    // ---------------------------------------------------------------
    // transferWithAuthorization / receiveWithAuthorization (EIP-3009 shape)
    // ---------------------------------------------------------------

    function test_transferWithAuthorizationReplaySameNonceReverts_stateUnchanged() public {
        uint256 pk = 0xB0B1;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);

        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 nonce = keccak256("transfer-auth-replay");
        bytes32 digest = _authDigest(
            token, token.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), owner, bob, 1 ether, validAfter, validBefore, nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
        assertEq(token.balanceOf(bob), 1 ether);
        assertTrue(token.authorizationState(owner, nonce));

        vm.expectRevert(EthereumWBTX.AuthUsedOrCanceled.selector);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);

        assertEq(token.balanceOf(bob), 1 ether);
        assertEq(token.balanceOf(owner), 4 ether);
    }

    function test_cancelAuthorizationThenUseReverts_stateUnchanged() public {
        uint256 pk = 0xB0B2;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);

        bytes32 nonce = keccak256("cancel-then-use");
        bytes32 cancelDigest = _cancelDigest(token, owner, nonce);
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(pk, cancelDigest);
        token.cancelAuthorization(owner, nonce, cv, cr, cs);
        assertTrue(token.authorizationState(owner, nonce));

        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 digest = _authDigest(
            token, token.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), owner, bob, 1 ether, validAfter, validBefore, nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.expectRevert(EthereumWBTX.AuthUsedOrCanceled.selector);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);

        assertEq(token.balanceOf(owner), 5 ether);
        assertEq(token.balanceOf(bob), 0);
    }

    function test_permitNonceAndAuthorizationStateAreIndependentNamespaces() public {
        uint256 pk = 0xB0B3;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);

        // Pick a bytes32 EIP-3009 nonce that is numerically identical to the
        // owner's current sequential ERC20Permit nonce, then show the two
        // consume entirely separate storage: `nonces(owner)` (Nonces.sol,
        // ERC20Permit) and `authorizationState[owner][nonce]` (EIP-3009 shape,
        // EthereumWBTX) never collide even when the raw values match.
        uint256 currentPermitNonce = token.nonces(owner);
        bytes32 sharedNonce = bytes32(currentPermitNonce);

        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 authDigest = _authDigest(
            token,
            token.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
            owner,
            bob,
            1 ether,
            validAfter,
            validBefore,
            sharedNonce
        );
        (uint8 av, bytes32 ar, bytes32 as_) = vm.sign(pk, authDigest);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, sharedNonce, av, ar, as_);
        assertTrue(token.authorizationState(owner, sharedNonce));

        // Consuming the EIP-3009 namespace at `sharedNonce` does not touch the
        // ERC20Permit sequential nonce.
        assertEq(token.nonces(owner), currentPermitNonce);

        // A permit signed with that same numeric nonce value still succeeds,
        // proving the namespaces are independent rather than colliding.
        uint256 deadline = block.timestamp + 1 days;
        bytes32 permitDigest = _permitDigest(token, owner, bob, 2 ether, currentPermitNonce, deadline);
        (uint8 pv, bytes32 pr, bytes32 ps) = vm.sign(pk, permitDigest);
        token.permit(owner, bob, 2 ether, deadline, pv, pr, ps);

        assertEq(token.nonces(owner), currentPermitNonce + 1);
        assertEq(token.allowance(owner, bob), 2 ether);
    }

    function test_receiveWithAuthorizationByNonPayeeReverts_stateUnchanged() public {
        uint256 pk = 0xB0B4;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);

        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 nonce = keccak256("receive-non-payee");
        bytes32 digest = _authDigest(
            token, token.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(), owner, bob, 1 ether, validAfter, validBefore, nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.prank(alice);
        vm.expectRevert(EthereumWBTX.CallerMustBePayee.selector);
        token.receiveWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);

        assertEq(token.balanceOf(bob), 0);
        assertFalse(token.authorizationState(owner, nonce));
    }

    function test_transferWithAuthorizationFailsAcrossChainIdChangeAndWorksAgainWhenRestored() public {
        uint256 pk = 0xB0B5;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);

        _snapshotChainId = block.chainid;
        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 nonce = keccak256("chain-change-nonce");
        bytes32 digest = _authDigest(
            token, token.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), owner, bob, 1 ether, validAfter, validBefore, nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.chainId(_snapshotChainId + 1);
        vm.expectRevert(EthereumWBTX.AuthInvalid.selector);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
        assertEq(token.balanceOf(bob), 0);
        assertFalse(token.authorizationState(owner, nonce));

        vm.chainId(_snapshotChainId);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
        assertEq(token.balanceOf(bob), 1 ether);
    }

    function test_receiveWithAuthorizationFailsAcrossSecondTokenInstance() public {
        uint256 pk = 0xB0B6;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);
        vm.prank(bridge);
        otherToken.mint(owner, 5 ether);

        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 nonce = keccak256("cross-token-nonce");
        // Bound to `otherToken`'s EIP-712 domain (different verifying contract).
        bytes32 digest = _authDigest(
            otherToken,
            otherToken.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
            owner,
            bob,
            1 ether,
            validAfter,
            validBefore,
            nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.prank(bob);
        vm.expectRevert(EthereumWBTX.AuthInvalid.selector);
        token.receiveWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
        assertEq(token.balanceOf(bob), 0);
        assertFalse(token.authorizationState(owner, nonce));

        // Valid against the token it was actually signed for.
        vm.prank(bob);
        otherToken.receiveWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
        assertEq(otherToken.balanceOf(bob), 1 ether);
    }

    // ---------------------------------------------------------------
    // allowance / router integration shape
    // ---------------------------------------------------------------

    function test_approveTransferFromRouterPattern() public {
        vm.prank(bridge);
        token.mint(alice, 10 ether);

        vm.prank(alice);
        token.approve(address(this), 4 ether);

        token.transferFrom(alice, bob, 4 ether);

        assertEq(token.balanceOf(bob), 4 ether);
        assertEq(token.balanceOf(alice), 6 ether);
        assertEq(token.allowance(alice, address(this)), 0);
    }

    function test_infiniteAllowanceIsNotDecrementedOnTransferFrom() public {
        vm.prank(bridge);
        token.mint(alice, 10 ether);

        vm.prank(alice);
        token.approve(address(this), type(uint256).max);

        token.transferFrom(alice, bob, 4 ether);

        assertEq(token.balanceOf(bob), 4 ether);
        assertEq(token.allowance(alice, address(this)), type(uint256).max);
    }

    function test_increaseAllowanceViaReApprove() public {
        vm.prank(bridge);
        token.mint(alice, 10 ether);

        vm.startPrank(alice);
        token.approve(bob, 2 ether);
        assertEq(token.allowance(alice, bob), 2 ether);
        token.approve(bob, 5 ether);
        vm.stopPrank();

        assertEq(token.allowance(alice, bob), 5 ether);
    }

    // ---------------------------------------------------------------
    // issuance pause scope
    // ---------------------------------------------------------------

    function test_pauseIssuanceBlocksOnlyMint_transfersApprovalsPermitsAuthAndBurnStillWork() public {
        uint256 pk = 0xFACE;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 10 ether);

        vm.prank(pauser);
        token.pauseIssuance();

        vm.prank(bridge);
        vm.expectRevert(EthereumWBTX.IssuanceIsPaused.selector);
        token.mint(owner, 1);

        // transfer still works.
        vm.prank(owner);
        assertTrue(token.transfer(bob, 1 ether));
        assertEq(token.balanceOf(bob), 1 ether);

        // approve still works.
        vm.prank(owner);
        token.approve(alice, 1 ether);
        assertEq(token.allowance(owner, alice), 1 ether);

        // permit still works.
        uint256 deadline = block.timestamp + 1 days;
        bytes32 permitDigest = _permitDigest(token, owner, bob, 1 ether, token.nonces(owner), deadline);
        (uint8 pv, bytes32 pr, bytes32 ps) = vm.sign(pk, permitDigest);
        token.permit(owner, bob, 1 ether, deadline, pv, pr, ps);
        assertEq(token.allowance(owner, bob), 1 ether);

        // transferWithAuthorization still works.
        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 nonce = keccak256("pause-auth-nonce");
        bytes32 authDigest = _authDigest(
            token, token.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), owner, bob, 1 ether, validAfter, validBefore, nonce
        );
        (uint8 av, bytes32 ar, bytes32 as_) = vm.sign(pk, authDigest);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, av, ar, as_);

        // burn via the bridge role holder still works.
        uint256 balanceBefore = token.balanceOf(owner);
        vm.prank(bridge);
        token.burn(owner, 1 ether);
        assertEq(token.balanceOf(owner), balanceBefore - 1 ether);

        // unpause restores mint.
        vm.prank(unpauser);
        token.unpauseIssuance();
        vm.prank(bridge);
        token.mint(owner, 1 ether);
    }

    // ---------------------------------------------------------------
    // rescue boundary
    // ---------------------------------------------------------------

    function test_rescueERC20CannotRescueSelfButRescuesForeignMock() public {
        MockForeignERC20 foreign = new MockForeignERC20();
        foreign.transfer(address(token), 100 ether);

        vm.prank(rescuer);
        vm.expectRevert(EthereumWBTX.CannotRescueSelf.selector);
        token.rescueERC20(IERC20(address(token)), bob, 1);

        vm.prank(rescuer);
        token.rescueERC20(IERC20(address(foreign)), bob, 100 ether);
        assertEq(foreign.balanceOf(bob), 100 ether);
        assertEq(foreign.balanceOf(address(token)), 0);
    }

    // ---------------------------------------------------------------
    // mint/burn role lockdown + bridge wiring
    // ---------------------------------------------------------------

    function test_grantAndRevokeMinterBurnerRolesAlwaysRevertEvenForAdmin() public {
        bytes32 minterRole = token.MINTER_ROLE();
        bytes32 burnerRole = token.BURNER_ROLE();

        vm.startPrank(admin);
        vm.expectRevert(EthereumWBTX.MintBurnRoleBridgeOnly.selector);
        token.grantRole(minterRole, admin);

        vm.expectRevert(EthereumWBTX.MintBurnRoleBridgeOnly.selector);
        token.grantRole(burnerRole, admin);

        vm.expectRevert(EthereumWBTX.MintBurnRoleBridgeOnly.selector);
        token.revokeRole(minterRole, bridge);

        vm.expectRevert(EthereumWBTX.MintBurnRoleBridgeOnly.selector);
        token.revokeRole(burnerRole, bridge);
        vm.stopPrank();

        assertTrue(token.hasRole(minterRole, bridge));
        assertTrue(token.hasRole(burnerRole, bridge));
        assertFalse(token.hasRole(minterRole, admin));
        assertFalse(token.hasRole(burnerRole, admin));
    }

    function test_setBridgeZeroAddressAndAlreadySetRevert_stateUnchanged() public {
        EthereumWBTX fresh = new EthereumWBTX(admin, 0, CAP);

        vm.prank(admin);
        vm.expectRevert(EthereumWBTX.ZeroAddress.selector);
        fresh.setBridge(address(0));
        assertEq(fresh.bridge(), address(0));

        vm.prank(admin);
        fresh.setBridge(bridge);
        assertEq(fresh.bridge(), bridge);

        vm.prank(admin);
        vm.expectRevert(EthereumWBTX.BridgeAlreadySet.selector);
        fresh.setBridge(alice);
        assertEq(fresh.bridge(), bridge);
    }

    // ---------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------

    function _permitDigest(
        EthereumWBTX t,
        address owner,
        address spender,
        uint256 value,
        uint256 nonce,
        uint256 deadline
    ) internal view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonce, deadline));
        return keccak256(abi.encodePacked("\x19\x01", t.DOMAIN_SEPARATOR(), structHash));
    }

    function _authDigest(
        EthereumWBTX t,
        bytes32 typehash,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce
    ) internal view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(typehash, from, to, value, validAfter, validBefore, nonce));
        return keccak256(abi.encodePacked("\x19\x01", t.DOMAIN_SEPARATOR(), structHash));
    }

    function _cancelDigest(EthereumWBTX t, address authorizer, bytes32 nonce) internal view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(t.CANCEL_AUTHORIZATION_TYPEHASH(), authorizer, nonce));
        return keccak256(abi.encodePacked("\x19\x01", t.DOMAIN_SEPARATOR(), structHash));
    }
}
