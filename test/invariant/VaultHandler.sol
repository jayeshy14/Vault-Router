// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { Vault } from "../../src/Vault.sol";
import { AllocatorFacet } from "../../src/facets/AllocatorFacet.sol";
import { FeeFacet } from "../../src/facets/FeeFacet.sol";
import { GuardFacet } from "../../src/facets/GuardFacet.sol";
import { WithdrawQueueFacet } from "../../src/facets/WithdrawQueueFacet.sol";

import { HarnessUSDC } from "../helpers/VaultHarness.sol";
import { MockProtocol } from "../mocks/MockProtocol.sol";
import { MockComet } from "../mocks/MockComet.sol";

/// @title VaultHandler
/// @notice Drives the vault through a bounded but adversarial space of
///         operations for the invariant runner: many actors depositing,
///         withdrawing, queueing, and cancelling; the curator reshuffling and
///         (un)quarantining strategies; yield, losses, donations, fee changes,
///         time travel, and breaker pokes. Every call is wrapped so an
///         individual revert is a no-op for that step, letting the fuzzer keep
///         exploring deeper state instead of dead-ending.
contract VaultHandler is Test {
    Vault internal vault;
    HarnessUSDC internal usdc;
    MockProtocol internal mockProtocol;
    MockComet internal comet;
    address internal owner;
    bytes32 internal mockId;
    bytes32 internal compoundId;

    address[3] internal actors;
    uint256[] internal requestIds;

    /// @dev Ghost counter proving deposits truly executed (not silently caught),
    ///      so the invariants are exercised against non-trivial state.
    uint256 public ghostDeposits;

    constructor(
        Vault _vault,
        HarnessUSDC _usdc,
        MockProtocol _mock,
        MockComet _comet,
        address _owner,
        bytes32 _mockId,
        bytes32 _compoundId
    ) {
        vault = _vault;
        usdc = _usdc;
        mockProtocol = _mock;
        comet = _comet;
        owner = _owner;
        mockId = _mockId;
        compoundId = _compoundId;
        actors[0] = makeAddr("actorA");
        actors[1] = makeAddr("actorB");
        actors[2] = makeAddr("actorC");
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    // -----------------------------------------------------------------------
    // User actions
    // -----------------------------------------------------------------------

    function deposit(uint256 actorSeed, uint256 amount) external {
        address a = _actor(actorSeed);
        amount = bound(amount, 1, 1e12);
        usdc.mint(a, amount);
        vm.startPrank(a);
        usdc.approve(address(vault), amount);
        // Count only deposits that actually minted shares. A deposit can succeed
        // yet mint zero shares when the vault holds assets but has zero supply
        // (e.g. strategy yield credited before the first deposit), which would
        // otherwise make the non-triviality guard misfire.
        try vault.deposit(amount, a) returns (uint256 sh) {
            if (sh > 0) ghostDeposits++;
        } catch { }
        vm.stopPrank();
    }

    function withdraw(uint256 actorSeed, uint256 amount) external {
        address a = _actor(actorSeed);
        uint256 maxA = vault.maxWithdraw(a);
        if (maxA == 0) return;
        amount = bound(amount, 1, maxA);
        vm.prank(a);
        try vault.withdraw(amount, a, a) { } catch { }
    }

    function redeem(uint256 actorSeed, uint256 shares) external {
        address a = _actor(actorSeed);
        uint256 bal = vault.balanceOf(a);
        if (bal == 0) return;
        shares = bound(shares, 1, bal);
        vm.prank(a);
        try vault.redeem(shares, a, a) { } catch { }
    }

    function requestWithdraw(uint256 actorSeed, uint256 shares) external {
        address a = _actor(actorSeed);
        uint256 bal = vault.balanceOf(a);
        if (bal == 0) return;
        shares = bound(shares, 1, bal);
        vm.prank(a);
        try vault.requestWithdraw(shares, a) returns (uint256 id) {
            requestIds.push(id);
        } catch { }
    }

    function cancelWithdraw(uint256 idSeed) external {
        if (requestIds.length == 0) return;
        uint256 id = requestIds[idSeed % requestIds.length];
        // Cancel must be sent by the request owner; recover it from the queue.
        address reqOwner = WithdrawQueueFacet(address(vault)).withdrawRequest(id).owner;
        if (reqOwner == address(0)) return;
        vm.prank(reqOwner);
        try vault.cancelWithdraw(id) { } catch { }
    }

    function fulfillWithdraw(uint256 idSeed) external {
        if (requestIds.length == 0) return;
        uint256 id = requestIds[idSeed % requestIds.length];
        vm.prank(owner); // owner is an implicit curator
        try vault.fulfillWithdraw(id) { } catch { }
    }

    // -----------------------------------------------------------------------
    // Curator / owner actions
    // -----------------------------------------------------------------------

    function reallocate(uint16 mockBps, uint16 compBps) external {
        mockBps = uint16(bound(mockBps, 0, 9000));
        compBps = uint16(bound(compBps, 0, 9000));
        if (uint256(mockBps) + compBps > 10_000) compBps = 10_000 - mockBps;

        bytes32[] memory ids = new bytes32[](2);
        uint16[] memory b = new uint16[](2);
        ids[0] = mockId;
        ids[1] = compoundId;
        b[0] = mockBps;
        b[1] = compBps;
        vm.prank(owner);
        try AllocatorFacet(address(vault)).setAllocation(ids, b) { } catch { }

        vm.roll(block.number + 1);
        vm.prank(owner);
        try AllocatorFacet(address(vault)).rebalance() { } catch { }
    }

    function quarantine(uint256 which) external {
        bytes32 id = which % 2 == 0 ? mockId : compoundId;
        vm.prank(owner);
        try AllocatorFacet(address(vault)).quarantineStrategy(id) { } catch { }
    }

    function release(uint256 which) external {
        bytes32 id = which % 2 == 0 ? mockId : compoundId;
        vm.prank(owner);
        try AllocatorFacet(address(vault)).releaseStrategy(id) { } catch { }
    }

    function setFees(uint16 perfBps, uint16 mgmtBps) external {
        perfBps = uint16(bound(perfBps, 0, 5000));
        mgmtBps = uint16(bound(mgmtBps, 0, 1000));
        vm.startPrank(owner);
        try FeeFacet(address(vault)).setPerformanceFee(perfBps) { } catch { }
        try FeeFacet(address(vault)).setManagementFee(mgmtBps) { } catch { }
        vm.stopPrank();
    }

    function guardPoke() external {
        try GuardFacet(address(vault)).guardCheckpoint() { } catch { }
    }

    // -----------------------------------------------------------------------
    // Environment: yield, loss, donation, time
    // -----------------------------------------------------------------------

    function accrueYield(uint256 which, uint256 amount) external {
        // Yield/donation only make sense on a live vault; crediting assets while
        // supply is zero is unreachable in production and would trap deposits at
        // zero-share mints, making the run vacuous.
        if (vault.totalSupply() == 0) return;
        amount = bound(amount, 0, 1e12);
        if (amount == 0) return;
        if (which % 2 == 0) {
            mockProtocol._testAccrueYield(address(vault), amount);
        } else {
            comet._testAccrueYield(address(vault), amount);
        }
    }

    function simulateLoss(uint256 amount) external {
        uint256 pos = mockProtocol.balanceOf(address(vault));
        if (pos == 0) return;
        amount = bound(amount, 1, pos);
        mockProtocol._testSimulateLoss(address(vault), amount);
    }

    function donate(uint256 amount) external {
        if (vault.totalSupply() == 0) return; // see accrueYield: avoid the zero-supply trap
        amount = bound(amount, 0, 1e12);
        if (amount == 0) return;
        usdc.mint(address(vault), amount);
    }

    function passTime(uint256 dt) external {
        dt = bound(dt, 1, 30 days);
        vm.warp(block.timestamp + dt);
    }
}
