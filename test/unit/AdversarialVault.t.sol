// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test, stdError } from "forge-std/Test.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import { Vault } from "../../src/Vault.sol";
import { IDiamond } from "../../src/interfaces/IDiamond.sol";
import { IDiamondCut } from "../../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../../src/interfaces/IDiamondLoupe.sol";
import { IERC173 } from "../../src/interfaces/IERC173.sol";

import { DiamondCutFacet } from "../../src/facets/DiamondCutFacet.sol";
import { DiamondLoupeFacet } from "../../src/facets/DiamondLoupeFacet.sol";
import { OwnershipFacet } from "../../src/facets/OwnershipFacet.sol";
import { AllocatorFacet } from "../../src/facets/AllocatorFacet.sol";
import { GuardFacet } from "../../src/facets/GuardFacet.sol";
import { FeeFacet } from "../../src/facets/FeeFacet.sol";
import { RolesFacet } from "../../src/facets/RolesFacet.sol";
import { LockFacet } from "../../src/facets/LockFacet.sol";
import { WithdrawQueueFacet } from "../../src/facets/WithdrawQueueFacet.sol";
import { IdleStrategyFacet } from "../../src/facets/strategies/IdleStrategyFacet.sol";

import { LibAllocator } from "../../src/libraries/LibAllocator.sol";
import { LibDiamond } from "../../src/libraries/LibDiamond.sol";
import { LibGuard } from "../../src/libraries/LibGuard.sol";
import { LibLock } from "../../src/libraries/LibLock.sol";
import { LibFees } from "../../src/libraries/LibFees.sol";

import { MockProtocol } from "../mocks/MockProtocol.sol";
import { MockStrategyFacet } from "../mocks/MockStrategyFacet.sol";
import { ReentrantToken } from "../mocks/ReentrantToken.sol";

contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

/// @title AdversarialVaultTest
/// @notice Attacker-minded coverage. Instead of asserting the happy path, each
///         test puts on a black hat: it tries to inflate first-deposit shares,
///         weaponise the permissionless circuit-breaker poke, retroactively
///         reprice fees, escape the curator's risk bounds, panic the allocator's
///         arithmetic, resurrect a quarantine flag, shadow a native selector,
///         lock funds, and break the share-lock and reentrancy guards. Where a
///         known loophole is unfixed (the internal audit's F07/F08/F10/F40), the
///         test REPRODUCES it so the behaviour is pinned and regressions surface;
///         where a fix exists (F01 share-lock, reentrancy, inflation offset), the
///         test attacks it adversarially to prove it actually holds.
contract AdversarialVaultTest is Test {
    MockUSDC internal usdc;
    MockProtocol internal mockProtocol;
    Vault internal vault;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal attacker = makeAddr("attacker");
    address internal feeRec = makeAddr("feeRec");

    bytes32 internal constant MOCK_ID = bytes32("mock");

    function setUp() public {
        usdc = new MockUSDC();
        mockProtocol = new MockProtocol(IERC20(address(usdc)));
        vault = _deployVault(IERC20(address(usdc)));

        vm.prank(owner);
        MockStrategyFacet(address(vault)).mockSetProtocol(mockProtocol);
        vm.prank(owner);
        AllocatorFacet(address(vault)).registerStrategy(MOCK_ID, _mockConfig());
    }

    // =======================================================================
    // 1. ERC-4626 inflation / first-depositor donation attack
    //    Attack the OZ virtual-share offset (DECIMALS_OFFSET = 6). A working
    //    mitigation makes the classic "seed 1 wei, donate, tax the victim"
    //    play unprofitable and leaves the victim near whole.
    // =======================================================================

    function test_Inflation_FirstDepositorDonationIsUnprofitable() public {
        uint256 donation = 10_000 * 1e6;
        uint256 victimDeposit = 10_000 * 1e6;

        // Attacker is the very first depositor with the smallest possible stake.
        usdc.mint(attacker, 1 + donation);
        vm.startPrank(attacker);
        usdc.approve(address(vault), 1);
        vault.deposit(1, attacker);
        // Then inflates share price by donating straight to the vault balance.
        usdc.transfer(address(vault), donation);
        vm.stopPrank();

        // Victim deposits at the inflated price.
        usdc.mint(alice, victimDeposit);
        vm.startPrank(alice);
        usdc.approve(address(vault), victimDeposit);
        uint256 victimShares = vault.deposit(victimDeposit, alice);
        vm.stopPrank();

        assertGt(victimShares, 0, "virtual shares must prevent the victim minting zero shares");

        // Victim exits first.
        vm.prank(alice);
        uint256 victimOut = vault.redeem(victimShares, alice, alice);

        // Then the attacker exits and tallies their P&L.
        uint256 attackerShares = vault.balanceOf(attacker);
        vm.prank(attacker);
        uint256 attackerOut = vault.redeem(attackerShares, attacker, attacker);

        // Victim is made nearly whole (only dust rounding lost to virtual shares).
        assertGe(victimOut, (victimDeposit * 9990) / 10_000, "victim must not be materially diluted by the donation");

        // The attacker funded the inflation and cannot recoup it: their total out
        // is strictly less than the 1 wei + donation they put in. The donation is
        // a gift to honest holders, exactly as the offset intends.
        assertLt(attackerOut, 1 + donation, "donation attack must be unprofitable for the attacker");
    }

    // =======================================================================
    // 2. Circuit-breaker griefing via the permissionless poke (audit F07)
    //    `guardCheckpoint` is permissionless and COMMITS the pause latch. Its
    //    price comes from totalAssets(), which counts raw idle balanceOf, so a
    //    bare donation can move it past the bound and latch the vault closed.
    // =======================================================================

    function test_GuardCheckpoint_DonationLatchesBreakerAndFreezesVault() public {
        _deposit(alice, 1000 * 1e6);

        vm.prank(owner);
        GuardFacet(address(vault)).setMaxSharePriceDelta(100); // 1% bound

        // Establish the baseline checkpoint (the setUp/first deposit left it 0
        // because _guard returns early while supply was still 0).
        GuardFacet(address(vault)).guardCheckpoint();
        assertGt(GuardFacet(address(vault)).lastSharePrice(), 0, "baseline armed");
        assertFalse(GuardFacet(address(vault)).paused(), "not paused yet");

        // Attacker donates >1% of NAV directly, then pokes the breaker. No
        // deposit, no privilege, donation is unrecoverable dust to the attacker
        // but it sticks the whole vault into a paused state.
        usdc.mint(attacker, 50 * 1e6); // 5% of NAV, well past the 1% bound
        vm.prank(attacker);
        usdc.transfer(address(vault), 50 * 1e6);

        vm.prank(attacker);
        GuardFacet(address(vault)).guardCheckpoint();

        assertTrue(GuardFacet(address(vault)).paused(), "F07: permissionless donation latched the breaker");

        // Consequence: every user entry/exit now reverts EnforcedPause.
        usdc.mint(bob, 1e6);
        vm.startPrank(bob);
        usdc.approve(address(vault), 1e6);
        vm.expectRevert(LibGuard.EnforcedPause.selector);
        vault.deposit(1e6, bob);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(LibGuard.EnforcedPause.selector);
        vault.withdraw(1e6, alice, alice);
    }

    function test_GuardLatch_CuratorCannotUnpause_OnlyOwnerRecovers() public {
        _deposit(alice, 1000 * 1e6);

        address curator = makeAddr("curator");
        vm.prank(owner);
        RolesFacet(address(vault)).setCurator(curator, true);

        vm.prank(owner);
        GuardFacet(address(vault)).setMaxSharePriceDelta(100);
        GuardFacet(address(vault)).guardCheckpoint(); // baseline

        usdc.mint(attacker, 50 * 1e6);
        vm.prank(attacker);
        usdc.transfer(address(vault), 50 * 1e6);
        vm.prank(attacker);
        GuardFacet(address(vault)).guardCheckpoint();
        assertTrue(GuardFacet(address(vault)).paused(), "latched");

        // The lower-trust curator key (the seat meant for an always-on AI
        // keeper) cannot self-heal: recovery is gated on the cold owner (F19).
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(LibDiamond.NotContractOwner.selector, curator, owner));
        GuardFacet(address(vault)).unpause();

        vm.prank(owner);
        GuardFacet(address(vault)).unpause();
        assertFalse(GuardFacet(address(vault)).paused(), "only the owner could clear the latch");
    }

    // =======================================================================
    // 3. Fee setters do not accrue first (audit F08)
    //    Raising the management fee after a long quiet window applies the NEW
    //    rate to time that elapsed under the OLD rate, over-diluting holders.
    // =======================================================================

    function test_FeeSetter_RaisingMgmtFeeRepricesElapsedTimeRetroactively() public {
        vm.prank(owner);
        FeeFacet(address(vault)).setFeeRecipient(feeRec);

        // Alice deposits while the management fee is 0; this also stamps
        // lastFeeAccrual via the deposit's post-accrue bootstrap.
        _deposit(alice, 1_000_000 * 1e6);
        uint256 supply = vault.totalSupply();
        assertEq(vault.balanceOf(feeRec), 0, "no fee accrued yet");

        // 180 quiet days pass with the fee still at 0 -> a correct, accrue-first
        // design would owe ~0 management fee for this window.
        uint256 elapsed = 180 days;
        vm.warp(block.timestamp + elapsed);

        // Owner now raises the management fee to the 10% cap.
        vm.prank(owner);
        FeeFacet(address(vault)).setManagementFee(1000);

        // Any subsequent op triggers _accrueFees, which charges the FULL 180-day
        // backlog at the brand-new 10% rate.
        _deposit(bob, 1e6);

        uint256 feeShares = vault.balanceOf(feeRec);
        uint256 chargedAtNewRate =
            (supply * 1000 * elapsed) / (uint256(LibFees.BPS_DENOMINATOR) * LibFees.SECONDS_PER_YEAR);

        assertGt(feeShares, 0, "F08: fee charged retroactively over a zero-rate period");
        assertApproxEqRel(
            feeShares, chargedAtNewRate, 1e15, "the whole elapsed window was repriced at the new 10% rate"
        );
    }

    // =======================================================================
    // 4. Curator is unbounded at the zero-default risk parameters (audit F10)
    //    The "bounded AI curator" guarantee depends on idleReserveBps /
    //    maxRebalanceDeltaBps / maxSharePriceDeltaBps being set. All default 0.
    // =======================================================================

    function test_UnboundedCurator_DeploysEntireNavAndBricksSyncWithdraw() public {
        _deposit(alice, 1000 * 1e6);

        // Defaults confirm the curator is unbounded out of the box.
        assertEq(AllocatorFacet(address(vault)).idleReserveBps(), 0, "no idle floor by default");
        assertEq(AllocatorFacet(address(vault)).maxRebalanceDelta(), 0, "no churn bound by default");

        // A compromised/over-eager curator key shoves 100% into one illiquid
        // strategy in a single block; nothing in the contract stops it.
        address curator = makeAddr("curator");
        vm.prank(owner);
        RolesFacet(address(vault)).setCurator(curator, true);

        bytes32[] memory ids = new bytes32[](1);
        uint16[] memory bps = new uint16[](1);
        ids[0] = MOCK_ID;
        bps[0] = 10_000; // 100%, allowed because idleReserveBps == 0
        vm.prank(curator);
        AllocatorFacet(address(vault)).setAllocation(ids, bps);

        vm.roll(block.number + 1);
        vm.prank(curator);
        AllocatorFacet(address(vault)).rebalance();

        assertEq(usdc.balanceOf(address(vault)), 0, "F10: full NAV deployable, zero idle left");

        // Honest holder can no longer exit synchronously: no idle to pay them.
        vm.prank(alice);
        vm.expectRevert(); // ERC4626 reverts: assets exceed available idle liquidity
        vault.withdraw(1000 * 1e6, alice, alice);
    }

    function test_BoundedCurator_ChurnCapStopsTheSameMove() public {
        // The mitigation, asserted for contrast: with the churn bound set, the
        // identical 100% shove is rejected before any funds move.
        _deposit(alice, 1000 * 1e6);
        vm.prank(owner);
        AllocatorFacet(address(vault)).setMaxRebalanceDelta(5000); // 50% cap

        bytes32[] memory ids = new bytes32[](1);
        uint16[] memory bps = new uint16[](1);
        ids[0] = MOCK_ID;
        bps[0] = 10_000;
        vm.prank(owner);
        AllocatorFacet(address(vault)).setAllocation(ids, bps);

        vm.roll(block.number + 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(AllocatorFacet.RebalanceDeltaTooLarge.selector, 10_000, 5000));
        AllocatorFacet(address(vault)).rebalance();
    }

    // =======================================================================
    // 5. Per-call churn bound is NOT cumulative (audit F40)
    //    The bound caps a single rebalance; chained across consecutive blocks a
    //    curator relocates far more than the per-call cap suggests.
    // =======================================================================

    function test_ChurnBound_CircumventedAcrossConsecutiveBlocks() public {
        _deposit(alice, 1000 * 1e6);
        vm.prank(owner);
        AllocatorFacet(address(vault)).setMaxRebalanceDelta(5000); // 50% per call

        // Block 1: 0% -> 50% (a 5000 bps move, exactly at the bound).
        _setAlloc(MOCK_ID, 5000);
        vm.roll(block.number + 1);
        vm.prank(owner);
        AllocatorFacet(address(vault)).rebalance();
        assertEq(mockProtocol.balanceOf(address(vault)), 500 * 1e6, "50% deployed in block 1");

        // Block 2: 50% -> 100% (another 5000 bps move, again within the bound).
        _setAlloc(MOCK_ID, 10_000);
        vm.roll(block.number + 1);
        vm.prank(owner);
        AllocatorFacet(address(vault)).rebalance();

        // Net effect: 100% relocated despite a "50% per rebalance" cap. The
        // one-block throttle limits frequency, not cumulative magnitude.
        assertEq(mockProtocol.balanceOf(address(vault)), 1000 * 1e6, "F40: 100% relocated over two blocks");
    }

    // =======================================================================
    // 6. setAllocation arithmetic panic on duplicate ids (audit F27)
    //    The running total is a uint16; duplicated ids let the sum blow past
    //    65535 and panic (0x11) instead of a clean AllocationExceedsBudget.
    // =======================================================================

    function test_SetAllocation_DuplicateIdsTriggerArithmeticPanic() public {
        uint256 n = 7; // 7 * 10000 = 70000 > type(uint16).max
        bytes32[] memory ids = new bytes32[](n);
        uint16[] memory bps = new uint16[](n);
        for (uint256 i; i < n; i++) {
            ids[i] = MOCK_ID; // same registered id repeated; no dedup in setAllocation
            bps[i] = 10_000;
        }

        vm.prank(owner);
        vm.expectRevert(stdError.arithmeticError); // Panic(0x11) overflow, not the descriptive revert
        AllocatorFacet(address(vault)).setAllocation(ids, bps);
    }

    // =======================================================================
    // 7. Quarantine flag survives removeStrategy (audit F35)
    //    Re-registering a previously-quarantined id silently resurrects it in a
    //    quarantined state: invisible to NAV and unfundable until manual release.
    // =======================================================================

    function test_ReRegisterAfterQuarantine_SilentlyBornQuarantined() public {
        vm.startPrank(owner);
        AllocatorFacet(address(vault)).quarantineStrategy(MOCK_ID);
        AllocatorFacet(address(vault)).removeStrategy(MOCK_ID);
        // Re-register the same id with a fresh, healthy config.
        AllocatorFacet(address(vault)).registerStrategy(MOCK_ID, _mockConfig());
        vm.stopPrank();

        // The strategy is "active" yet still flagged quarantined from before.
        assertTrue(AllocatorFacet(address(vault)).isQuarantined(MOCK_ID), "F35: stale quarantine flag carried over");

        // So any attempt to fund it reverts with a confusing, unrelated-looking error.
        bytes32[] memory ids = new bytes32[](1);
        uint16[] memory bps = new uint16[](1);
        ids[0] = MOCK_ID;
        bps[0] = 5000;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(AllocatorFacet.AllocationToQuarantined.selector, MOCK_ID));
        AllocatorFacet(address(vault)).setAllocation(ids, bps);
    }

    // =======================================================================
    // 8. diamondCut can register a selector that shadows a native function
    //    (audit F22). The cut "succeeds" and the loupe diverges, but native
    //    code keeps winning routing, so the upgrade is a silent no-op.
    // =======================================================================

    function test_DiamondCut_ShadowingNativeSelectorIsASilentNoOp() public {
        // Point the native ERC-4626 deposit selector at an unrelated facet.
        OwnershipFacet shadow = new OwnershipFacet();
        bytes4 depositSel = bytes4(keccak256("deposit(uint256,address)"));

        IDiamond.FacetCut[] memory cuts = new IDiamond.FacetCut[](1);
        bytes4[] memory sels = new bytes4[](1);
        sels[0] = depositSel;
        cuts[0] = IDiamond.FacetCut({
            facetAddress: address(shadow), action: IDiamond.FacetCutAction.Add, functionSelectors: sels
        });

        // The cut is accepted (native selectors are never in the facet map, so
        // the duplicate-add guard does not fire) and the loupe now lies.
        vm.prank(owner);
        IDiamondCut(address(vault)).diamondCut(cuts, address(0), "");
        assertEq(
            IDiamondLoupe(address(vault)).facetAddress(depositSel),
            address(shadow),
            "F22: loupe diverges, reports the shadow facet for deposit"
        );

        // But native deposit still wins dispatch: a real deposit behaves normally,
        // proving the "upgrade" changed nothing.
        _deposit(alice, 100 * 1e6);
        assertGt(vault.balanceOf(alice), 0, "native deposit still minted shares");
        assertEq(vault.totalAssets(), 100 * 1e6, "native deposit unaffected by the shadow cut");
    }

    // =======================================================================
    // 9. EIP-2535 mandates ERC-165, but supportsInterface is not implemented
    //    (audit F21): the call reverts UnknownSelector instead of returning bool.
    // =======================================================================

    function test_SupportsInterface_IsNotImplemented() public view {
        (bool ok,) = address(vault).staticcall(abi.encodeWithSignature("supportsInterface(bytes4)", bytes4(0x01ffc9a7)));
        assertFalse(ok, "F21: supportsInterface reverts (no ERC-165), failing conformance checks");
    }

    // =======================================================================
    // 10. Stray ETH is permanently trapped (audit F29)
    //     The diamond is payable but the USDC-only design has no sweep path.
    // =======================================================================

    function test_StrayETH_IsPermanentlyLocked() public {
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool ok,) = address(vault).call{ value: 1 ether }("");
        assertTrue(ok, "diamond receive() accepts ETH");
        assertEq(address(vault).balance, 1 ether, "ETH sits in the vault");

        // There is no recovery selector anywhere on the surface.
        (bool swept,) = address(vault).call(abi.encodeWithSignature("sweepETH(address)", attacker));
        assertFalse(swept, "F29: no ETH rescue path exists, the 1 ether is stuck forever");
    }

    // =======================================================================
    // 11. Share-lock semantics: it locks the WHOLE balance, not just the new
    //     deposit, and it blocks even queueing an async exit within the window.
    // =======================================================================

    function test_ShareLock_LocksEntireBalanceNotJustTheFreshDeposit() public {
        // Alice builds a large position while the lock is disabled.
        _deposit(alice, 1000 * 1e6);
        uint256 oldShares = vault.balanceOf(alice);

        // Owner now arms the lock; Alice tops up by a single wei to herself.
        vm.prank(owner);
        LockFacet(address(vault)).setShareLockPeriod(1 hours);
        _deposit(alice, 1);

        // Her ENTIRE balance (the old 1000 USDC of shares, not just the 1 wei
        // top-up) is now frozen for the window, contrary to "freshly minted".
        uint256 unlockAt = LockFacet(address(vault)).lockedUntil(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LibLock.SharesLocked.selector, alice, unlockAt));
        vault.redeem(oldShares, alice, alice);

        // It clears once the window elapses.
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(alice);
        vault.redeem(oldShares, alice, alice);
        assertGt(usdc.balanceOf(alice), 0, "redeem works after the lock expires");
    }

    function test_ShareLock_BlocksAsyncQueueRequestWithinWindow() public {
        vm.prank(owner);
        LockFacet(address(vault)).setShareLockPeriod(1 hours);

        _deposit(alice, 1000 * 1e6);
        uint256 shares = vault.balanceOf(alice);

        // The async queue is the intended escape hatch for illiquid exits, yet a
        // just-deposited holder cannot even ENTER it: requestWithdraw escrows via
        // _transfer, which trips the lock. The exit path is unavailable exactly
        // when a fresh depositor might need it.
        uint256 unlockAt = LockFacet(address(vault)).lockedUntil(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LibLock.SharesLocked.selector, alice, unlockAt));
        vault.requestWithdraw(shares, alice);
    }

    // =======================================================================
    // 12. Reentrancy: the native ERC-4626 surface's nonReentrant must hold.
    //     Driven by a malicious asset that re-enters from inside transferFrom.
    // =======================================================================

    function test_Reentrancy_DepositIsBlockedByGuard() public {
        ReentrantToken evil = new ReentrantToken();
        Vault evilVault = _deployVault(IERC20(address(evil)));
        evil.setVault(address(evilVault));

        evil.mint(alice, 1000 * 1e6);
        vm.startPrank(alice);
        evil.approve(address(evilVault), type(uint256).max);
        evil.arm(true); // re-enter Vault.deposit from inside transferFrom

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        evilVault.deposit(1000 * 1e6, alice);
        vm.stopPrank();
    }

    // =======================================================================
    // 13. Performance-fee HWM reset on supply->0 is NOT a free re-appreciation
    //     primitive (audit F25 dismissal, verified adversarially). The attacker
    //     tries to dodge the perf fee by draining the vault; the fee is charged
    //     at the all-time-high price BEFORE supply hits zero.
    // =======================================================================

    function test_PerformanceFee_HwmResetIsNotExploitable() public {
        vm.prank(owner);
        FeeFacet(address(vault)).setFeeRecipient(feeRec);
        vm.prank(owner);
        FeeFacet(address(vault)).setPerformanceFee(2000); // 20%

        _deposit(alice, 1000 * 1e6);

        // Vault gains 50% (donated as idle yield), lifting the share price well
        // above the high-water mark.
        usdc.mint(address(vault), 500 * 1e6);

        // Alice fully exits, hoping the supply->0 HWM reset lets the gain escape
        // the performance fee.
        uint256 aliceShares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);

        // The fee recipient was paid on the profit during the exit's accrual,
        // so the gain did NOT slip through fee-free.
        assertGt(vault.balanceOf(feeRec), 0, "F25: performance fee captured before the HWM reset, not dodged");
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    function _deposit(address from, uint256 amount) internal {
        usdc.mint(from, amount);
        vm.startPrank(from);
        usdc.approve(address(vault), amount);
        vault.deposit(amount, from);
        vm.stopPrank();
    }

    function _setAlloc(bytes32 id, uint16 bps) internal {
        bytes32[] memory ids = new bytes32[](1);
        uint16[] memory b = new uint16[](1);
        ids[0] = id;
        b[0] = bps;
        vm.prank(owner);
        AllocatorFacet(address(vault)).setAllocation(ids, b);
    }

    function _mockConfig() internal pure returns (LibAllocator.StrategyConfig memory) {
        return LibAllocator.StrategyConfig({
            totalAssetsSelector: MockStrategyFacet.mockTotalAssets.selector,
            depositSelector: MockStrategyFacet.mockDeposit.selector,
            withdrawSelector: MockStrategyFacet.mockWithdraw.selector,
            harvestSelector: MockStrategyFacet.mockHarvest.selector,
            capBps: 0,
            active: false
        });
    }

    function _deployVault(IERC20 asset_) internal returns (Vault) {
        DiamondCutFacet cut = new DiamondCutFacet();
        DiamondLoupeFacet loupe = new DiamondLoupeFacet();
        OwnershipFacet ownership = new OwnershipFacet();
        IdleStrategyFacet idle = new IdleStrategyFacet();
        AllocatorFacet allocator = new AllocatorFacet();
        GuardFacet guard = new GuardFacet();
        FeeFacet fee = new FeeFacet();
        RolesFacet roles = new RolesFacet();
        LockFacet lock = new LockFacet();
        WithdrawQueueFacet queue = new WithdrawQueueFacet();
        MockStrategyFacet mock = new MockStrategyFacet();

        IDiamond.FacetCut[] memory cuts = new IDiamond.FacetCut[](11);
        cuts[0] = _fc(address(cut), _cutSel());
        cuts[1] = _fc(address(loupe), _loupeSel());
        cuts[2] = _fc(address(ownership), _ownSel());
        cuts[3] = _fc(address(idle), _idleSel());
        cuts[4] = _fc(address(allocator), _allocSel());
        cuts[5] = _fc(address(guard), _guardSel());
        cuts[6] = _fc(address(fee), _feeSel());
        cuts[7] = _fc(address(roles), _rolesSel());
        cuts[8] = _fc(address(lock), _lockSel());
        cuts[9] = _fc(address(queue), _queueSel());
        cuts[10] = _fc(address(mock), _mockSel());

        return new Vault(asset_, "Vault Router", "vUSDC", owner, cuts, address(0), "");
    }

    function _fc(address facet, bytes4[] memory sels) internal pure returns (IDiamond.FacetCut memory) {
        return IDiamond.FacetCut({ facetAddress: facet, action: IDiamond.FacetCutAction.Add, functionSelectors: sels });
    }

    function _cutSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](1);
        s[0] = IDiamondCut.diamondCut.selector;
    }

    function _loupeSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](4);
        s[0] = IDiamondLoupe.facets.selector;
        s[1] = IDiamondLoupe.facetFunctionSelectors.selector;
        s[2] = IDiamondLoupe.facetAddresses.selector;
        s[3] = IDiamondLoupe.facetAddress.selector;
    }

    function _ownSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](2);
        s[0] = IERC173.owner.selector;
        s[1] = IERC173.transferOwnership.selector;
    }

    function _idleSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](1);
        s[0] = IdleStrategyFacet.idleTotalAssets.selector;
    }

    function _allocSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](16);
        s[0] = AllocatorFacet.registerStrategy.selector;
        s[1] = AllocatorFacet.removeStrategy.selector;
        s[2] = AllocatorFacet.setAllocation.selector;
        s[3] = AllocatorFacet.setIdleReserve.selector;
        s[4] = AllocatorFacet.setStrategyCap.selector;
        s[5] = AllocatorFacet.setMaxRebalanceDelta.selector;
        s[6] = AllocatorFacet.rebalance.selector;
        s[7] = AllocatorFacet.quarantineStrategy.selector;
        s[8] = AllocatorFacet.releaseStrategy.selector;
        s[9] = AllocatorFacet.strategies.selector;
        s[10] = AllocatorFacet.idleAssets.selector;
        s[11] = AllocatorFacet.isQuarantined.selector;
        s[12] = AllocatorFacet.strategyTotalAssets.selector;
        s[13] = AllocatorFacet.targetAllocation.selector;
        s[14] = AllocatorFacet.maxRebalanceDelta.selector;
        s[15] = AllocatorFacet.idleReserveBps.selector;
    }

    function _guardSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](7);
        s[0] = GuardFacet.setMaxSharePriceDelta.selector;
        s[1] = GuardFacet.pause.selector;
        s[2] = GuardFacet.unpause.selector;
        s[3] = GuardFacet.guardCheckpoint.selector;
        s[4] = GuardFacet.paused.selector;
        s[5] = GuardFacet.maxSharePriceDeltaBps.selector;
        s[6] = GuardFacet.lastSharePrice.selector;
    }

    function _feeSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](8);
        s[0] = FeeFacet.setFeeRecipient.selector;
        s[1] = FeeFacet.setPerformanceFee.selector;
        s[2] = FeeFacet.setManagementFee.selector;
        s[3] = FeeFacet.feeRecipient.selector;
        s[4] = FeeFacet.performanceFeeBps.selector;
        s[5] = FeeFacet.managementFeeBps.selector;
        s[6] = FeeFacet.highWaterMark.selector;
        s[7] = FeeFacet.lastFeeAccrual.selector;
    }

    function _rolesSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](2);
        s[0] = RolesFacet.setCurator.selector;
        s[1] = RolesFacet.isCurator.selector;
    }

    function _lockSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](3);
        s[0] = LockFacet.setShareLockPeriod.selector;
        s[1] = LockFacet.shareLockPeriod.selector;
        s[2] = LockFacet.lockedUntil.selector;
    }

    function _queueSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](3);
        s[0] = WithdrawQueueFacet.nextWithdrawRequestId.selector;
        s[1] = WithdrawQueueFacet.pendingWithdrawShares.selector;
        s[2] = WithdrawQueueFacet.withdrawRequest.selector;
    }

    function _mockSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](8);
        s[0] = MockStrategyFacet.mockSetProtocol.selector;
        s[1] = MockStrategyFacet.mockProtocol.selector;
        s[2] = MockStrategyFacet.mockTotalAssets.selector;
        s[3] = MockStrategyFacet.mockDeposit.selector;
        s[4] = MockStrategyFacet.mockWithdraw.selector;
        s[5] = MockStrategyFacet.mockHarvest.selector;
        s[6] = MockStrategyFacet.mockSetReverting.selector;
        s[7] = MockStrategyFacet.mockSetRevertOnMove.selector;
    }
}
