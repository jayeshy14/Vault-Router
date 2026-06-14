// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AllocatorFacet } from "../src/facets/AllocatorFacet.sol";
import { MorphoStrategyFacet } from "../src/facets/strategies/MorphoStrategyFacet.sol";
import { PendlePtStrategyFacet } from "../src/facets/strategies/PendlePtStrategyFacet.sol";
import { LibAllocator } from "../src/libraries/LibAllocator.sol";

import { IMorpho } from "../src/interfaces/external/IMorpho.sol";
import { IPendleRouter } from "../src/interfaces/external/IPendleRouter.sol";
import { IPPrincipalToken } from "../src/interfaces/external/IPPrincipalToken.sol";
import { IPYLpOracle } from "../src/interfaces/external/IPYLpOracle.sol";

/// @title RegisterStrategies
/// @notice Registers the Morpho and/or Pendle strategies on an ALREADY-DEPLOYED
///         Vault Router diamond. Use this after `DeployArbitrum` (which deploys
///         and cuts in every facet but only registers the strategies that have a
///         baked-in default market, i.e. Aave and Compound).
///
/// @dev Owner-gated calls, so the broadcaster must be the vault's current owner.
///      Each strategy is wired only if its env address(es) are present, and is
///      skipped (not reverted) if it is already registered, so the script is safe
///      to re-run. No allocation is set — that stays a curator decision via
///      `setAllocation` + `rebalance`.
///
/// Required env:
///   PRIVATE_KEY_ARB   owner key (broadcaster); `0x` prefix optional, falls back to PRIVATE_KEY
///   VAULT             deployed Vault (diamond) address
///
/// Optional env (a strategy is registered only when its inputs are set):
///   MORPHO_VAULT      Metamorpho ERC-4626 USDC vault
///   PENDLE_ROUTER / PENDLE_MARKET / PENDLE_PT     Pendle PT market inputs
///   PENDLE_ORACLE / PENDLE_TWAP / PENDLE_SLIPPAGE_BPS   optional Pendle tuning
contract RegisterStrategies is Script {
    bytes32 internal constant MORPHO_ID = bytes32("morpho");
    bytes32 internal constant PENDLE_ID = bytes32("pendle");

    address internal vault;

    function run() external {
        uint256 pk = _loadDeployerKey();
        vault = vm.envAddress("VAULT");
        console2.log("Vault (diamond):", vault);

        vm.startBroadcast(pk);
        _wireMorpho();
        _wirePendle();
        vm.stopBroadcast();
    }

    function _wireMorpho() internal {
        address mVault = vm.envOr("MORPHO_VAULT", address(0));
        if (mVault == address(0)) {
            console2.log("morpho: skipped (set MORPHO_VAULT to enable)");
            return;
        }
        if (_isRegistered(MORPHO_ID)) {
            console2.log("morpho: already registered, skipping");
            return;
        }
        MorphoStrategyFacet(vault).MorphoSetVaultConfig(IMorpho(mVault));
        AllocatorFacet(vault).registerStrategy(MORPHO_ID, _morphoConfig());
        console2.log("morpho: registered (metamorpho vault)", mVault);
    }

    function _wirePendle() internal {
        address router = vm.envOr("PENDLE_ROUTER", address(0));
        address market = vm.envOr("PENDLE_MARKET", address(0));
        address pt = vm.envOr("PENDLE_PT", address(0));
        if (router == address(0) || market == address(0) || pt == address(0)) {
            console2.log("pendle: skipped (set PENDLE_ROUTER/MARKET/PT to enable)");
            return;
        }
        if (_isRegistered(PENDLE_ID)) {
            console2.log("pendle: already registered, skipping");
            return;
        }
        PendlePtStrategyFacet(vault).pendleSetConfig(IPendleRouter(router), market, IPPrincipalToken(pt));

        address oracle = vm.envOr("PENDLE_ORACLE", address(0));
        if (oracle != address(0)) {
            uint32 twap = uint32(vm.envOr("PENDLE_TWAP", uint256(900)));
            PendlePtStrategyFacet(vault).pendleSetOracle(IPYLpOracle(oracle), twap);
        }
        uint256 slippage = vm.envOr("PENDLE_SLIPPAGE_BPS", uint256(0));
        if (slippage != 0) PendlePtStrategyFacet(vault).pendleSetSlippage(uint16(slippage));

        AllocatorFacet(vault).registerStrategy(PENDLE_ID, _pendleConfig());
        console2.log("pendle: registered (router / market)", router, market);
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    function _isRegistered(bytes32 id) internal view returns (bool) {
        return AllocatorFacet(vault).strategyConfig(id).active;
    }

    function _morphoConfig() internal pure returns (LibAllocator.StrategyConfig memory) {
        return LibAllocator.StrategyConfig({
            totalAssetsSelector: MorphoStrategyFacet.morphoTotalAssets.selector,
            depositSelector: MorphoStrategyFacet.morphoDeposit.selector,
            withdrawSelector: MorphoStrategyFacet.morphoWithdraw.selector,
            harvestSelector: MorphoStrategyFacet.morphoHarvest.selector,
            capBps: 0,
            active: false
        });
    }

    function _pendleConfig() internal pure returns (LibAllocator.StrategyConfig memory) {
        return LibAllocator.StrategyConfig({
            totalAssetsSelector: PendlePtStrategyFacet.pendleTotalAssets.selector,
            depositSelector: PendlePtStrategyFacet.pendleDeposit.selector,
            withdrawSelector: PendlePtStrategyFacet.pendleWithdraw.selector,
            harvestSelector: PendlePtStrategyFacet.pendleHarvest.selector,
            capBps: 0,
            active: false
        });
    }

    /// @dev Loads the owner key from `PRIVATE_KEY_ARB` (falling back to
    ///      `PRIVATE_KEY`), tolerating a value with or without the `0x` prefix.
    function _loadDeployerKey() internal view returns (uint256) {
        string memory raw = vm.envOr("PRIVATE_KEY_ARB", vm.envOr("PRIVATE_KEY", string("")));
        require(bytes(raw).length != 0, "set PRIVATE_KEY_ARB (or PRIVATE_KEY)");
        bytes memory b = bytes(raw);
        bool prefixed = b.length >= 2 && b[0] == 0x30 && (b[1] == 0x78 || b[1] == 0x58); // "0x" / "0X"
        if (!prefixed) raw = string.concat("0x", raw);
        return uint256(vm.parseBytes32(raw));
    }
}
