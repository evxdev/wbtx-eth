// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title EthereumWBTX
/// @notice Ethereum ERC-20 representation of BTX. This is intentionally separate
///         from EVX-native WBTX and must be minted/burned only by the Ethereum
///         wrapper bridge.
///
/// X-3 (wBTX two-product reserve reconciliation) DISAMBIGUATION: this token's
/// on-chain identity is `Ethereum-Wrapped BTX` / `eWBTX` — deliberately NOT the
/// EVX-native token's identity (`packages/contracts-bridge/src/WBTX.sol`, whose
/// exact ERC20 name/symbol strings this contract must never reproduce — see
/// `scripts/check-ewbtx-identity.sh`). The two were previously byte-identical
/// in name/symbol, which made a mis-pointed Ethereum-wrapper vault (custodying
/// the SAME BTX the native leg already counts) visually indistinguishable from
/// the real thing.
/// The canonical cross-chain identity of THIS token is the triple
/// `(chainId, address(this), PRODUCT_ID)`; `PRODUCT_ID` must equal
/// `keccak256("EVX:WBTX:ETH_WRAPPER:v1")` — the exact same literal
/// `packages/contracts-bridge/src/WBTXProductIds.sol`'s `ETH_WRAPPER` constant
/// hashes (a different Solidity compilation unit / chain, so it is re-declared
/// here rather than imported; `EthereumWBTXTest.t.sol` pins the literal).
contract EthereumWBTX is ERC20, ERC20Permit, AccessControlDefaultAdminRules {
    using ECDSA for bytes32;
    using SafeERC20 for IERC20;

    /// @notice X-3: this product's canonical identifier, bound into the
    ///         reconciler's disjointness census under the SAME literal as
    ///         `WBTXProductIds.ETH_WRAPPER` (contracts-bridge, EVX chain).
    bytes32 public constant PRODUCT_ID = keccak256("EVX:WBTX:ETH_WRAPPER:v1");

    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant RESCUER_ROLE = keccak256("RESCUER_ROLE");

    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant CANCEL_AUTHORIZATION_TYPEHASH =
        keccak256("CancelAuthorization(address authorizer,bytes32 nonce)");

    uint256 public constant SAT_SCALE = 1e10;

    mapping(address => mapping(bytes32 => bool)) public authorizationState;

    address public bridge;
    bool public issuancePaused;
    uint256 public maxSupply;

    event BridgeSet(address indexed bridge);
    event IssuancePaused(address indexed by);
    event IssuanceUnpaused(address indexed by);
    event MaxSupplySet(uint256 maxSupply);
    event Rescued(address indexed token, address indexed to, uint256 amount);
    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);
    event AuthorizationCanceled(address indexed authorizer, bytes32 indexed nonce);

    error IssuanceIsPaused();
    error MaxSupplyExceeded();
    error MaxSupplyBelowCurrent();
    error BridgeAlreadySet();
    error MintBurnRoleBridgeOnly();
    error CannotRescueSelf();
    error ZeroAddress();
    error AuthInvalid();
    error AuthNotYetValid();
    error AuthExpired();
    error AuthUsedOrCanceled();
    error CallerMustBePayee();

    constructor(address admin, uint48 adminDelay, uint256 maxSupply_)
        ERC20("Ethereum-Wrapped BTX", "eWBTX")
        ERC20Permit("Ethereum-Wrapped BTX")
        AccessControlDefaultAdminRules(adminDelay, admin)
    {
        maxSupply = maxSupply_;
        emit MaxSupplySet(maxSupply_);
    }

    function decimals() public pure override returns (uint8) {
        return 18;
    }

    modifier whenIssuanceNotPaused() {
        if (issuancePaused) revert IssuanceIsPaused();
        _;
    }

    function setBridge(address bridge_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bridge_ == address(0)) revert ZeroAddress();
        if (bridge != address(0)) revert BridgeAlreadySet();
        bridge = bridge_;
        _grantRole(MINTER_ROLE, bridge_);
        _grantRole(BURNER_ROLE, bridge_);
        emit BridgeSet(bridge_);
    }

    function grantRole(bytes32 role, address account) public override {
        if (role == MINTER_ROLE || role == BURNER_ROLE) revert MintBurnRoleBridgeOnly();
        super.grantRole(role, account);
    }

    function revokeRole(bytes32 role, address account) public override {
        if (role == MINTER_ROLE || role == BURNER_ROLE) revert MintBurnRoleBridgeOnly();
        super.revokeRole(role, account);
    }

    function mint(address to, uint256 value) external onlyRole(MINTER_ROLE) whenIssuanceNotPaused {
        uint256 cap = maxSupply;
        if (cap != 0 && totalSupply() + value > cap) revert MaxSupplyExceeded();
        _mint(to, value);
    }

    function burn(address from, uint256 value) external onlyRole(BURNER_ROLE) {
        _burn(from, value);
    }

    function setMaxSupply(uint256 maxSupply_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (maxSupply_ != 0 && maxSupply_ < totalSupply()) revert MaxSupplyBelowCurrent();
        maxSupply = maxSupply_;
        emit MaxSupplySet(maxSupply_);
    }

    function pauseIssuance() external onlyRole(PAUSER_ROLE) {
        issuancePaused = true;
        emit IssuancePaused(msg.sender);
    }

    function unpauseIssuance() external onlyRole(UNPAUSER_ROLE) {
        issuancePaused = false;
        emit IssuanceUnpaused(msg.sender);
    }

    function rescueERC20(IERC20 token, address to, uint256 amount) external onlyRole(RESCUER_ROLE) {
        if (address(token) == address(this)) revert CannotRescueSelf();
        token.safeTransfer(to, amount);
        emit Rescued(address(token), to, amount);
    }

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        _checkWindow(validAfter, validBefore);
        _useAuthorization(
            from,
            nonce,
            keccak256(
                abi.encode(TRANSFER_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce)
            ),
            v,
            r,
            s
        );
        _transfer(from, to, value);
    }

    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (to != msg.sender) revert CallerMustBePayee();
        _checkWindow(validAfter, validBefore);
        _useAuthorization(
            from,
            nonce,
            keccak256(abi.encode(RECEIVE_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce)),
            v,
            r,
            s
        );
        _transfer(from, to, value);
    }

    function cancelAuthorization(address authorizer, bytes32 nonce, uint8 v, bytes32 r, bytes32 s) external {
        if (authorizationState[authorizer][nonce]) revert AuthUsedOrCanceled();
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(CANCEL_AUTHORIZATION_TYPEHASH, authorizer, nonce)));
        if (digest.recover(v, r, s) != authorizer) revert AuthInvalid();
        authorizationState[authorizer][nonce] = true;
        emit AuthorizationCanceled(authorizer, nonce);
    }

    function _checkWindow(uint256 validAfter, uint256 validBefore) private view {
        // Authorization validity is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp <= validAfter) revert AuthNotYetValid();
        // Authorization expiry is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= validBefore) revert AuthExpired();
    }

    function _useAuthorization(address from, bytes32 nonce, bytes32 structHash, uint8 v, bytes32 r, bytes32 s) private {
        if (authorizationState[from][nonce]) revert AuthUsedOrCanceled();
        if (_hashTypedDataV4(structHash).recover(v, r, s) != from) revert AuthInvalid();
        authorizationState[from][nonce] = true;
        emit AuthorizationUsed(from, nonce);
    }
}
