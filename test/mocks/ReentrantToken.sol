// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IReentryTarget {
    function deposit(uint256 assets, address receiver) external returns (uint256);
}

/// @title ReentrantToken
/// @notice Test-only malicious ERC-20 used as a vault asset to prove the native
///         ERC-4626 surface's `nonReentrant` guard actually holds. When armed,
///         the token re-enters `Vault.deposit` from inside its own
///         `transferFrom` — i.e. while the vault is mid-`_deposit` and the
///         reentrancy lock is engaged. The inner call must revert
///         `ReentrancyGuardReentrantCall`, and because this token does not catch
///         it, that revert bubbles up and aborts the whole outer deposit.
/// @dev A real USDC-style asset has no transfer callback, so this is the only
///      way to drive a token-mediated reentrancy in a unit test.
contract ReentrantToken is ERC20 {
    address public vault;
    bool public armed;
    bool private entered;

    constructor() ERC20("Reentrant USD", "rUSD") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setVault(address vault_) external {
        vault = vault_;
    }

    function arm(bool v) external {
        armed = v;
    }

    /// @dev The reentrancy is launched here because the vault pulls the deposit
    ///      via `safeTransferFrom` inside `_deposit`, where the guard is locked.
    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (armed && !entered && vault != address(0)) {
            entered = true;
            // Re-enter the locked vault. This MUST revert; we deliberately do
            // not wrap it in try/catch so the revert propagates and fails the
            // outer deposit, proving the guard works.
            IReentryTarget(vault).deposit(1, address(this));
        }
        return super.transferFrom(from, to, value);
    }
}
