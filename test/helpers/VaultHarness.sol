// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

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
import { CompoundV3StrategyFacet } from "../../src/facets/strategies/CompoundV3StrategyFacet.sol";
import { IComet } from "../../src/interfaces/external/IComet.sol";

import { LibAllocator } from "../../src/libraries/LibAllocator.sol";

import { MockProtocol } from "../mocks/MockProtocol.sol";
import { MockStrategyFacet } from "../mocks/MockStrategyFacet.sol";
import { MockComet } from "../mocks/MockComet.sol";

contract HarnessUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

/// @title VaultHarness
/// @notice Shared deploy + wiring for the fuzz, invariant, and integration
///         suites. Stands up a fully-loaded diamond (every facet) plus two real
///         strategy backends a test can run entirely locally: the mock protocol
///         (`MOCK_ID`) and a Compound III market via `MockComet` (`COMPOUND_ID`).
///         Keeping the 11-facet selector wiring in one place means the heavier
///         suites can focus on properties instead of plumbing.
abstract contract VaultHarness is Test {
    HarnessUSDC internal usdc;
    Vault internal vault;
    MockProtocol internal mockProtocol;
    MockComet internal comet;

    address internal owner = makeAddr("owner");

    bytes32 internal constant MOCK_ID = bytes32("mock");
    bytes32 internal constant COMPOUND_ID = bytes32("compound");

    function _deployHarness() internal {
        usdc = new HarnessUSDC();
        mockProtocol = new MockProtocol(IERC20(address(usdc)));
        comet = new MockComet(IERC20(address(usdc)));
        vault = _deployVault(IERC20(address(usdc)));

        vm.startPrank(owner);
        MockStrategyFacet(address(vault)).mockSetProtocol(mockProtocol);
        CompoundV3StrategyFacet(address(vault)).compoundSetConfig(IComet(address(comet)));
        vm.stopPrank();
    }

    function _registerMock() internal {
        vm.prank(owner);
        AllocatorFacet(address(vault)).registerStrategy(MOCK_ID, _mockConfig());
    }

    function _registerCompound() internal {
        vm.prank(owner);
        AllocatorFacet(address(vault)).registerStrategy(COMPOUND_ID, _compoundConfig());
    }

    // -----------------------------------------------------------------------
    // Common helpers
    // -----------------------------------------------------------------------

    function _deposit(address from, uint256 amount) internal returns (uint256 shares) {
        usdc.mint(from, amount);
        vm.startPrank(from);
        usdc.approve(address(vault), amount);
        shares = vault.deposit(amount, from);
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

    function _setAlloc2(bytes32 id0, uint16 b0, bytes32 id1, uint16 b1) internal {
        bytes32[] memory ids = new bytes32[](2);
        uint16[] memory b = new uint16[](2);
        ids[0] = id0;
        ids[1] = id1;
        b[0] = b0;
        b[1] = b1;
        vm.prank(owner);
        AllocatorFacet(address(vault)).setAllocation(ids, b);
    }

    function _rebalance() internal {
        vm.roll(block.number + 1);
        vm.prank(owner);
        AllocatorFacet(address(vault)).rebalance();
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

    function _compoundConfig() internal pure returns (LibAllocator.StrategyConfig memory) {
        return LibAllocator.StrategyConfig({
            totalAssetsSelector: CompoundV3StrategyFacet.compoundTotalAssets.selector,
            depositSelector: CompoundV3StrategyFacet.compoundDeposit.selector,
            withdrawSelector: CompoundV3StrategyFacet.compoundWithdraw.selector,
            harvestSelector: CompoundV3StrategyFacet.compoundHarvest.selector,
            capBps: 0,
            active: false
        });
    }

    // -----------------------------------------------------------------------
    // Deploy + selector wiring
    // -----------------------------------------------------------------------

    function _deployVault(IERC20 asset_) internal returns (Vault) {
        address cut = address(new DiamondCutFacet());
        address loupe = address(new DiamondLoupeFacet());
        address ownership = address(new OwnershipFacet());
        address idle = address(new IdleStrategyFacet());
        address allocator = address(new AllocatorFacet());
        address guard = address(new GuardFacet());
        address fee = address(new FeeFacet());
        address roles = address(new RolesFacet());
        address lock = address(new LockFacet());
        address queue = address(new WithdrawQueueFacet());
        address mock = address(new MockStrategyFacet());
        address compound = address(new CompoundV3StrategyFacet());

        IDiamond.FacetCut[] memory cuts = new IDiamond.FacetCut[](12);
        cuts[0] = _fc(cut, _cutSel());
        cuts[1] = _fc(loupe, _loupeSel());
        cuts[2] = _fc(ownership, _ownSel());
        cuts[3] = _fc(idle, _idleSel());
        cuts[4] = _fc(allocator, _allocSel());
        cuts[5] = _fc(guard, _guardSel());
        cuts[6] = _fc(fee, _feeSel());
        cuts[7] = _fc(roles, _rolesSel());
        cuts[8] = _fc(lock, _lockSel());
        cuts[9] = _fc(queue, _queueSel());
        cuts[10] = _fc(mock, _mockSel());
        cuts[11] = _fc(compound, _compoundSel());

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
        s = new bytes4[](17);
        s[0] = AllocatorFacet.registerStrategy.selector;
        s[1] = AllocatorFacet.removeStrategy.selector;
        s[2] = AllocatorFacet.setAllocation.selector;
        s[3] = AllocatorFacet.setIdleReserve.selector;
        s[4] = AllocatorFacet.setStrategyCap.selector;
        s[5] = AllocatorFacet.setMaxRebalanceDelta.selector;
        s[6] = AllocatorFacet.rebalance.selector;
        s[7] = AllocatorFacet.quarantineStrategy.selector;
        s[8] = AllocatorFacet.releaseStrategy.selector;
        s[9] = AllocatorFacet.quarantineFailedStrategy.selector;
        s[10] = AllocatorFacet.strategies.selector;
        s[11] = AllocatorFacet.idleAssets.selector;
        s[12] = AllocatorFacet.isQuarantined.selector;
        s[13] = AllocatorFacet.strategyTotalAssets.selector;
        s[14] = AllocatorFacet.targetAllocation.selector;
        s[15] = AllocatorFacet.maxRebalanceDelta.selector;
        s[16] = AllocatorFacet.idleReserveBps.selector;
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

    function _compoundSel() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](6);
        s[0] = CompoundV3StrategyFacet.compoundSetConfig.selector;
        s[1] = CompoundV3StrategyFacet.compoundTotalAssets.selector;
        s[2] = CompoundV3StrategyFacet.compoundDeposit.selector;
        s[3] = CompoundV3StrategyFacet.compoundWithdraw.selector;
        s[4] = CompoundV3StrategyFacet.compoundHarvest.selector;
        s[5] = CompoundV3StrategyFacet.compoundComet.selector;
    }
}
