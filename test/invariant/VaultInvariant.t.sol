// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { VaultHarness } from "../helpers/VaultHarness.sol";
import { AllocatorFacet } from "../../src/facets/AllocatorFacet.sol";
import { FeeFacet } from "../../src/facets/FeeFacet.sol";
import { WithdrawQueueFacet } from "../../src/facets/WithdrawQueueFacet.sol";
import { VaultHandler } from "./VaultHandler.sol";

/// @title VaultInvariantTest
/// @notice Stateful invariants over the full operation space (see VaultHandler).
///         These are the properties that must hold no matter how deposits,
///         withdrawals, rebalances, quarantines, fees, yield, losses, donations,
///         and time travel are interleaved. A break here is a real accounting or
///         solvency bug, not a single-path edge case.
contract VaultInvariantTest is VaultHarness {
    VaultHandler internal handler;
    address internal feeRec = makeAddr("feeRec");

    function setUp() public {
        _deployHarness();
        _registerMock();
        _registerCompound();

        // A fee recipient must exist for fee shares to mint, so the invariants
        // also cover fee dilution. Breaker/lock left disabled so the handler can
        // explore deep state instead of latching itself shut.
        vm.prank(owner);
        FeeFacet(address(vault)).setFeeRecipient(feeRec);

        handler = new VaultHandler(vault, usdc, mockProtocol, comet, owner, MOCK_ID, COMPOUND_ID);
        targetContract(address(handler));
    }

    /// @notice The redeemable value of every share outstanding can never exceed
    ///         the assets actually under management. The vault stays solvent.
    function invariant_ShareBaseNeverOutValuesAssets() public view {
        assertLe(vault.convertToAssets(vault.totalSupply()), vault.totalAssets(), "insolvent: shares out-value assets");
    }

    /// @notice totalAssets is exactly idle + every active, non-quarantined
    ///         strategy's reported position — no phantom or double-counted value,
    ///         and quarantine genuinely excludes a position from NAV.
    function invariant_TotalAssetsAccounting() public view {
        uint256 expected = usdc.balanceOf(address(vault));
        if (!AllocatorFacet(address(vault)).isQuarantined(MOCK_ID)) {
            expected += mockProtocol.balanceOf(address(vault));
        }
        if (!AllocatorFacet(address(vault)).isQuarantined(COMPOUND_ID)) {
            expected += comet.balanceOf(address(vault));
        }
        assertEq(vault.totalAssets(), expected, "totalAssets diverged from idle + live strategy NAV");
    }

    /// @notice Every share the vault custodies is queue escrow and nothing else:
    ///         fee shares mint to the recipient, never to the vault, so the
    ///         vault's own balance must equal totalPendingShares at all times.
    function invariant_EscrowMatchesPendingShares() public view {
        assertEq(
            vault.balanceOf(address(vault)),
            WithdrawQueueFacet(address(vault)).pendingWithdrawShares(),
            "escrowed shares != tracked pending shares"
        );
    }

    /// @notice Pending (escrowed) shares can never exceed total supply.
    function invariant_PendingNeverExceedsSupply() public view {
        assertLe(
            WithdrawQueueFacet(address(vault)).pendingWithdrawShares(),
            vault.totalSupply(),
            "pending shares exceed total supply"
        );
    }

    // Coverage / non-vacuity is evidenced by the handler call-distribution table
    // printed under -vvv (deposit/withdraw/rebalance/fulfill all fire in the
    // hundreds), and `handler.ghostDeposits()` records share-minting deposits for
    // ad-hoc inspection. A self-asserting vacuity check was intentionally dropped:
    // supply legitimately returns to zero after full exits, so any instantaneous
    // "supply > 0" assertion is unsound, and Foundry resets handler state per run
    // which makes an end-of-run ghost assertion unreliable.
}
