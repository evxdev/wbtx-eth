// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";

contract ForeignToken is EthereumWBTX {
    constructor(address admin) EthereumWBTX(admin, 0, 0) { }

    function exposedMint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract EthereumWBTXTest is Test {
    EthereumWBTX internal token;

    address internal admin = address(0xA11CE);
    address internal bridge = address(0xB);
    address internal pauser = address(0xCAFE);
    address internal unpauser = address(0xDAD);
    address internal rescuer = address(0xA55E7);
    address internal alice = address(0x111);
    address internal bob = address(0x222);

    uint256 internal constant CAP = 1000 ether;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, CAP);
        vm.startPrank(admin);
        token.setBridge(bridge);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        token.grantRole(token.UNPAUSER_ROLE(), unpauser);
        token.grantRole(token.RESCUER_ROLE(), rescuer);
        vm.stopPrank();
    }

    function test_metadataAndDecimals() public view {
        assertEq(token.name(), "Ethereum-Wrapped BTX");
        assertEq(token.symbol(), "eWBTX");
        assertEq(token.decimals(), 18);
        assertEq(token.SAT_SCALE(), 1e10);
    }

    /// @notice X-3 (wBTX two-product reserve reconciliation): the disambiguating
    ///         identity must NEVER regress to the native token's exact strings
    ///         ("Wrapped BTX"/"wBTX") — that collision is precisely the finding
    ///         this rename closes. See also scripts/check-ewbtx-identity.sh
    ///         (grep-gate, CI-enforced).
    function test_metadata_neverRegressesToNativeWbtxIdentity() public view {
        assertTrue(keccak256(bytes(token.name())) != keccak256(bytes("Wrapped BTX")));
        assertTrue(keccak256(bytes(token.symbol())) != keccak256(bytes("wBTX")));
    }

    function test_productId_matchesContractsBridgeLiteral() public view {
        // Cross-chain/cross-package: WBTXProductIds.ETH_WRAPPER (EVX chain,
        // packages/contracts-bridge) hashes the IDENTICAL string literal.
        // A drift between the two copies can only happen if someone edits
        // one without the other -- this pins the literal on THIS side.
        assertEq(token.PRODUCT_ID(), keccak256("EVX:WBTX:ETH_WRAPPER:v1"));
    }

    function test_permitDomainSeparator_bindsTheNewName() public view {
        // EIP-712 domain separator changes with the token name (expected,
        // documented pre-launch migration cost -- see SPEC.md/PR notes).
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("Ethereum-Wrapped BTX")),
                keccak256(bytes("1")),
                block.chainid,
                address(token)
            )
        );
        assertEq(token.DOMAIN_SEPARATOR(), expected);
    }

    function test_setBridgeRejectsZeroAddress() public {
        EthereumWBTX fresh = new EthereumWBTX(admin, 0, CAP);

        vm.prank(admin);
        vm.expectRevert(EthereumWBTX.ZeroAddress.selector);
        fresh.setBridge(address(0));
    }

    function test_onlyBridgeCanMintAndBurn() public {
        vm.expectRevert();
        token.mint(alice, 1 ether);

        bytes32 minterRole = token.MINTER_ROLE();
        vm.prank(admin);
        vm.expectRevert(EthereumWBTX.MintBurnRoleBridgeOnly.selector);
        token.grantRole(minterRole, admin);

        vm.prank(bridge);
        token.mint(alice, 2 ether);
        assertEq(token.balanceOf(alice), 2 ether);

        vm.expectRevert();
        token.burn(alice, 1 ether);

        vm.prank(bridge);
        token.burn(alice, 1 ether);
        assertEq(token.balanceOf(alice), 1 ether);
    }

    function test_mintCapIsEnforced_stateUnchanged() public {
        vm.prank(bridge);
        token.mint(alice, CAP);
        assertEq(token.totalSupply(), CAP);

        vm.prank(bridge);
        vm.expectRevert(EthereumWBTX.MaxSupplyExceeded.selector);
        token.mint(alice, 1);

        assertEq(token.totalSupply(), CAP);
        assertEq(token.balanceOf(alice), CAP);
    }

    function test_pauseBlocksIssuanceButNotTransfers() public {
        vm.prank(bridge);
        token.mint(alice, 10 ether);

        vm.prank(pauser);
        token.pauseIssuance();

        vm.prank(bridge);
        vm.expectRevert(EthereumWBTX.IssuanceIsPaused.selector);
        token.mint(alice, 1);

        vm.prank(bridge);
        token.burn(alice, 1 ether);
        assertEq(token.balanceOf(alice), 9 ether);

        vm.prank(alice);
        assertTrue(token.transfer(bob, 3 ether));
        assertEq(token.balanceOf(alice), 6 ether);
        assertEq(token.balanceOf(bob), 3 ether);

        vm.prank(unpauser);
        token.unpauseIssuance();
        vm.prank(bridge);
        token.mint(alice, 1);
    }

    function test_rescueForeignTokenButNotSelf() public {
        ForeignToken foreign = new ForeignToken(admin);
        foreign.exposedMint(address(token), 5 ether);

        vm.prank(rescuer);
        token.rescueERC20(IERC20(address(foreign)), bob, 5 ether);
        assertEq(foreign.balanceOf(bob), 5 ether);

        vm.prank(rescuer);
        vm.expectRevert(EthereumWBTX.CannotRescueSelf.selector);
        token.rescueERC20(IERC20(address(token)), bob, 1);
    }

    function test_transferWithAuthorization_replayAndPayeeBinding() public {
        uint256 pk = 0xA11CE;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 5 ether);

        bytes32 nonce = keccak256("nonce");
        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;

        bytes32 digest = token.DOMAIN_SEPARATOR();
        bytes32 structHash = keccak256(
            abi.encode(token.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(), owner, bob, 1 ether, validAfter, validBefore, nonce)
        );
        digest = keccak256(abi.encodePacked("\x19\x01", digest, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.prank(alice);
        vm.expectRevert(EthereumWBTX.CallerMustBePayee.selector);
        token.receiveWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);

        vm.prank(bob);
        token.receiveWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
        assertEq(token.balanceOf(bob), 1 ether);

        vm.prank(bob);
        vm.expectRevert(EthereumWBTX.AuthUsedOrCanceled.selector);
        token.receiveWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, v, r, s);
    }

    function test_permitRejectsReplayAndWrongDomain() public {
        uint256 pk = 0xBEEF;
        address owner = vm.addr(pk);
        uint256 deadline = block.timestamp + 1 days;

        bytes32 permitTypehash =
            keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 structHash = keccak256(abi.encode(permitTypehash, owner, bob, 7 ether, token.nonces(owner), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        token.permit(owner, bob, 7 ether, deadline, v, r, s);
        assertEq(token.allowance(owner, bob), 7 ether);

        vm.expectRevert();
        token.permit(owner, bob, 7 ether, deadline, v, r, s);

        EthereumWBTX other = new EthereumWBTX(admin, 0, CAP);
        vm.expectRevert();
        other.permit(owner, bob, 7 ether, deadline, v, r, s);
    }

    function test_cancelAuthorizationBlocksLaterTransferAuthorization() public {
        uint256 pk = 0xCA11;
        address owner = vm.addr(pk);
        vm.prank(bridge);
        token.mint(owner, 2 ether);

        bytes32 nonce = keccak256("cancelled-nonce");
        bytes32 cancelDigest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                token.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(token.CANCEL_AUTHORIZATION_TYPEHASH(), owner, nonce))
            )
        );
        (uint8 cv, bytes32 cr, bytes32 cs) = vm.sign(pk, cancelDigest);
        token.cancelAuthorization(owner, nonce, cv, cr, cs);

        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 1 days;
        bytes32 transferDigest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                token.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        token.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
                        owner,
                        bob,
                        1 ether,
                        validAfter,
                        validBefore,
                        nonce
                    )
                )
            )
        );
        (uint8 tv, bytes32 tr, bytes32 ts) = vm.sign(pk, transferDigest);

        vm.expectRevert(EthereumWBTX.AuthUsedOrCanceled.selector);
        token.transferWithAuthorization(owner, bob, 1 ether, validAfter, validBefore, nonce, tv, tr, ts);
    }
}
