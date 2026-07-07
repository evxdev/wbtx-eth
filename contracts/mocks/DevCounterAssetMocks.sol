// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title DevCounterAssetMocks
/// @notice DEV/TEST-ONLY mock ERC20 counter-assets deployed by `DeployWBTXSettlement.s.sol` in
///         `ETH_WBTX_MODE=dev` when no real counter-asset addresses are configured via env. NEVER
///         deployed or allowlisted in `testnet`/`production` mode (see `DeployWBTXSettlement`'s
///         gating and `ValidateEthereumWBTXReadiness.checkSettlementReadiness`, which independently
///         rejects any allowlisted counter-asset that answers `isDevMock() == true`).
/// @dev Each mock exposes an open (unpermissioned) `mint` so smoke/dev tooling can fund arbitrary
///      test accounts, and implements the `isDevMock()` marker interface probed (via a tolerant
///      staticcall, mirroring the existing `_isQuorumReserveGate`-style convention in this package)
///      by production readiness checks. Real USDC/USDT/WBTC do not implement `isDevMock()`, so the
///      staticcall on those addresses reverts/returns no data and is treated as "not a dev mock".

/// @dev Plain OZ ERC20 mock (standard, boolean-returning transfer/transferFrom), USDC-shaped
///      (6 decimals).
contract DevMockUSDC is ERC20 {
    constructor() ERC20("Dev Mock USD Coin", "devUSDC") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function isDevMock() external pure returns (bool) {
        return true;
    }
}

/// @dev USDT-shaped mock: a standalone (non-OZ-inheriting) ERC20-ABI-compatible token whose
///      transfer/transferFrom return NOTHING (no `returns (bool)`), matching real mainnet USDT's
///      actual ABI and exercising SafeERC20's "tolerate missing return data" path. Mirrors
///      `test/WBTXSettlementTest.t.sol`'s `MockUSDT` fixture shape.
contract DevMockUSDT {
    string public name = "Dev Mock Tether USD";
    string public symbol = "devUSDT";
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

    function isDevMock() external pure returns (bool) {
        return true;
    }
}

/// @dev WBTC-shaped mock: 8 decimals, otherwise standard ERC20 behavior.
contract DevMockWBTC is ERC20 {
    constructor() ERC20("Dev Mock Wrapped BTC", "devWBTC") { }

    function decimals() public pure override returns (uint8) {
        return 8;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function isDevMock() external pure returns (bool) {
        return true;
    }
}
