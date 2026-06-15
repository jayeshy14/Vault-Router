// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { VaultHarness } from "../helpers/VaultHarness.sol";
import { AllocatorFacet } from "../../src/facets/AllocatorFacet.sol";
import { FeeFacet } from "../../src/facets/FeeFacet.sol";
import { GuardFacet } from "../../src/facets/GuardFacet.sol";
import { WithdrawQueueFacet } from "../../src/facets/WithdrawQueueFacet.sol";
import { LibGuard } from "../../src/libraries/LibGuard.sol";

/// @title LifecycleTest
/// @notice End-to-end, multi-facet integration flows that no single unit test
///         covers: capital routed across two real strategy facets at once, yield
///         and performance fees, a stuck strategy isolated via quarantine while a
///         depositor exits through the async queue, and a breaker trip-and-recover
///         cycle. Runs fully locally (Compound via MockComet, no fork needed).
contract LifecycleTest is VaultHarness {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal feeRec = makeAddr("feeRec");

    function setUp() public {
        _deployHarness();
        _registerMock();
        _registerCompound();
    }

    // -----------------------------------------------------------------------
    // A. Two strategies + yield + performance fee + full exit
    // -----------------------------------------------------------------------

    function test_Lifecycle_TwoStrategiesYieldFeesAndExit() public {
        vm.startPrank(owner);
        FeeFacet(address(vault)).setFeeRecipient(feeRec);
        FeeFacet(address(vault)).setPerformanceFee(2000); // 20% of profit
        vm.stopPrank();

        // Two depositors fund 2,000 USDC total.
        _deposit(alice, 1000 * 1e6);
        _deposit(bob, 1000 * 1e6);
        assertEq(vault.totalAssets(), 2000 * 1e6, "both deposits booked");

        // Split 50/50 across the mock and Compound strategies, zero idle.
        _setAlloc2(MOCK_ID, 5000, COMPOUND_ID, 5000);
        _rebalance();
        assertEq(mockProtocol.balanceOf(address(vault)), 1000 * 1e6, "50% to mock");
        assertEq(comet.balanceOf(address(vault)), 1000 * 1e6, "50% to compound");
        assertEq(usdc.balanceOf(address(vault)), 0, "fully deployed");

        // Both strategies earn 10% (200 USDC of yield total).
        mockProtocol._testAccrueYield(address(vault), 100 * 1e6);
        comet._testAccrueYield(address(vault), 100 * 1e6);
        assertEq(vault.totalAssets(), 2200 * 1e6, "yield reflected in NAV");

        // A small deposit triggers fee accrual; the recipient is paid the perf fee.
        _deposit(carol, 10 * 1e6);
        assertGt(vault.balanceOf(feeRec), 0, "performance fee minted on the gain");

        // Curator pulls everything back to idle so holders can exit synchronously.
        _setAlloc2(MOCK_ID, 0, COMPOUND_ID, 0);
        _rebalance();
        assertEq(mockProtocol.balanceOf(address(vault)), 0, "mock drained");
        assertEq(comet.balanceOf(address(vault)), 0, "compound drained");

        // Alice exits and is net positive (her yield, less the performance fee).
        uint256 aliceShares = vault.balanceOf(alice);
        vm.prank(alice);
        uint256 aliceOut = vault.redeem(aliceShares, alice, alice);
        assertGt(aliceOut, 1000 * 1e6, "alice captured yield net of fees");

        // The fee recipient can realise its shares too.
        uint256 feeShares = vault.balanceOf(feeRec);
        vm.prank(feeRec);
        uint256 feeOut = vault.redeem(feeShares, feeRec, feeRec);
        assertGt(feeOut, 0, "fee recipient realises its cut");

        // Solvency holds at the end.
        assertLe(vault.convertToAssets(vault.totalSupply()), vault.totalAssets(), "still solvent after full cycle");
    }

    // -----------------------------------------------------------------------
    // B. Stuck strategy isolated via quarantine; depositor exits via the queue
    // -----------------------------------------------------------------------

    function test_Lifecycle_StuckStrategyQuarantinedThenQueueExit() public {
        _deposit(alice, 1000 * 1e6);
        _setAlloc2(MOCK_ID, 5000, COMPOUND_ID, 5000);
        _rebalance();
        assertEq(usdc.balanceOf(address(vault)), 0, "fully deployed, nothing idle");

        // Compound's market becomes illiquid (withdraws revert).
        comet.setWithdrawReverts(true);

        // Alice queues a full async exit (sync withdraw is impossible: no idle).
        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        uint256 id = vault.requestWithdraw(shares, alice);

        // Curator tries to free liquidity by pulling both legs to 0. The mock leg
        // is withdrawn; the Compound leg reverts and is SKIPPED, not bricked.
        _setAlloc2(MOCK_ID, 0, COMPOUND_ID, 0);
        _rebalance();
        assertEq(usdc.balanceOf(address(vault)), 500 * 1e6, "mock leg freed; compound still stuck");

        // Fulfilling at the full (still-counting-compound) NAV is short on idle.
        uint256 owedFull = vault.convertToAssets(shares);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Vault_InsufficientIdleLiquidity(), owedFull, 500 * 1e6));
        vault.fulfillWithdraw(id);

        // Owner isolates the stuck strategy: it drops out of NAV, repricing the
        // claim down to what is actually liquid. Alice eats the stranded loss but
        // is no longer trapped.
        vm.prank(owner);
        AllocatorFacet(address(vault)).quarantineStrategy(COMPOUND_ID);
        assertEq(vault.totalAssets(), 500 * 1e6, "quarantine excludes the stuck position from NAV");

        vm.prank(owner);
        vault.fulfillWithdraw(id);

        assertApproxEqAbs(usdc.balanceOf(alice), 500 * 1e6, 10, "alice exits at the liquid NAV");
        assertEq(WithdrawQueueFacet(address(vault)).pendingWithdrawShares(), 0, "queue drained");
        assertEq(comet.balanceOf(address(vault)), 500 * 1e6, "stranded funds remain in the quarantined market");
    }

    // -----------------------------------------------------------------------
    // C. Circuit breaker trips on a real loss, owner recovers
    // -----------------------------------------------------------------------

    function test_Lifecycle_BreakerTripsOnLossThenOwnerRecovers() public {
        _deposit(alice, 1000 * 1e6);

        vm.prank(owner);
        GuardFacet(address(vault)).setMaxSharePriceDelta(500); // 5% bound
        GuardFacet(address(vault)).guardCheckpoint(); // baseline at NAV = 1000

        _setAlloc(MOCK_ID, 10_000); // 100% into mock so a loss hits NAV directly
        _rebalance();

        // The strategy loses 20% — far past the 5% bound.
        mockProtocol._testSimulateLoss(address(vault), 200 * 1e6);
        assertEq(vault.totalAssets(), 800 * 1e6, "20% loss realised in NAV");

        // The hot-path tripwire now reverts any entry/exit.
        usdc.mint(bob, 100 * 1e6);
        vm.startPrank(bob);
        usdc.approve(address(vault), 100 * 1e6);
        vm.expectPartialRevert(LibGuard.SharePriceDeviation.selector);
        vault.deposit(100 * 1e6, bob);
        vm.stopPrank();

        // A poke latches the pause so the freeze persists.
        GuardFacet(address(vault)).guardCheckpoint();
        assertTrue(GuardFacet(address(vault)).paused(), "breaker latched");

        // Owner accepts the new NAV and unpauses (rebaselines the checkpoint).
        vm.prank(owner);
        GuardFacet(address(vault)).unpause();
        assertFalse(GuardFacet(address(vault)).paused(), "recovered");

        // Operations resume at the new, lower share price.
        _deposit(bob, 100 * 1e6);
        assertGt(vault.balanceOf(bob), 0, "deposits resume after recovery");
    }

    // Local copy of Vault's custom error selector for the expectRevert above.
    function Vault_InsufficientIdleLiquidity() internal pure returns (bytes4) {
        return bytes4(keccak256("InsufficientIdleLiquidity(uint256,uint256)"));
    }
}
