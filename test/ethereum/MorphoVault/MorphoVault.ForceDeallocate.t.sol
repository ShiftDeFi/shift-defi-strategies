// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/interfaces/IERC20Metadata.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Errors} from "@shift-defi/core/libraries/Errors.sol";

import {IMorphoVault} from "contracts/interfaces/IMorphoVault.sol";

import {IMorphoCore} from "contracts/dependencies/morpho/IMorphoCore.sol";
import {IMorphoVaultV2} from "contracts/dependencies/morpho/IMorphoVaultV2.sol";

import {MorphoVaultBase} from "./MorphoVaultBase.t.sol";

/// @dev Vault V2 calls only the tests make.
interface IMorphoVaultV2Allocation {
    function adapters(uint256 index) external view returns (address);
    function allocate(address adapter, bytes memory data, uint256 assets) external;
    function isAllocator(address account) external view returns (bool);
}

/// @dev Market adapter calls only the tests make.
interface IMorphoMarketAdapterMarkets {
    function marketIdsLength() external view returns (uint256);
    function marketIds(uint256 index) external view returns (bytes32);
}

abstract contract MorphoVaultForceDeallocateTest is MorphoVaultBase {
    using Math for uint256;

    /// @dev Exit slippage allowed on top of the exited NAV; covers the Sentora vaults' 0.01% penalty.
    uint256 internal constant FORCE_DEALLOCATE_NAV_SLIPPAGE = ONE_PCT / 10;

    /// @dev The other Sentora vault: its adapter is not enabled on `morphoVault` and its markets lend another token.
    function _otherMorphoVault() internal pure virtual returns (address);

    /* Registry */

    function test_UpdateAdapterAndMarketRegistry_StoresInOrder() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);

        vm.expectEmit(address(morphoVaultStrategy));
        emit IMorphoVault.AdapterAndMarketRegistryUpdated();
        _setRegistry(registry);

        IMorphoVault.AdapterMarket[] memory stored = _strategy().adapterAndMarketRegistry();
        assertEq(stored.length, registry.length);
        for (uint256 i = 0; i < registry.length; ++i) {
            assertEq(stored[i].adapter, registry[i].adapter);
            assertEq(stored[i].marketId, registry[i].marketId);
        }
    }

    function test_UpdateAdapterAndMarketRegistry_EmptyClears() public {
        _setRegistry(_vaultRegistry(morphoVault));
        _setRegistry(new IMorphoVault.AdapterMarket[](0));

        assertEq(_strategy().adapterAndMarketRegistry().length, 0);
    }

    function testRevert_UpdateAdapterAndMarketRegistry_Unauthorized() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, users.alice, REGISTRY_MANAGER_ROLE
            )
        );
        vm.prank(users.alice);
        _strategy().updateAdapterAndMarketRegistry(registry);
    }

    function testRevert_UpdateAdapterAndMarketRegistry_ZeroAddress() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);
        registry[0].adapter = address(0);

        vm.expectRevert(Errors.ZeroAddress.selector);
        _setRegistry(registry);
    }

    function testRevert_UpdateAdapterAndMarketRegistry_AdapterNotFromFactory() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);
        registry[0].adapter = makeAddr("NOT_AN_ADAPTER");

        vm.expectRevert(abi.encodeWithSelector(IMorphoVault.AdapterNotFromFactory.selector, registry[0].adapter));
        _setRegistry(registry);
    }

    function testRevert_UpdateAdapterAndMarketRegistry_AdapterNotEnabledOnVault() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);
        registry[0].adapter = IMorphoVaultV2Allocation(_otherMorphoVault()).adapters(0);

        vm.expectRevert(abi.encodeWithSelector(IMorphoVault.AdapterNotEnabledOnVault.selector, registry[0].adapter));
        _setRegistry(registry);
    }

    function testRevert_UpdateAdapterAndMarketRegistry_MarketLendsOtherToken() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);
        registry[0].marketId = _vaultRegistry(_otherMorphoVault())[0].marketId;

        vm.expectRevert(IMorphoVault.InvalidMarketId.selector);
        _setRegistry(registry);
    }

    function testRevert_UpdateAdapterAndMarketRegistry_UnknownMarket() public {
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);
        registry[0].marketId = keccak256("UNKNOWN_MARKET");

        vm.expectRevert(IMorphoVault.InvalidMarketId.selector);
        _setRegistry(registry);
    }

    /* Exit */

    function test_ExitTarget_Full_ForceDeallocatesFromRegistry() public {
        _enterStrategy();
        _setRegistry(_vaultRegistry(morphoVault));
        uint256 positionAssets = _drainVaultIdle();

        uint256 navBefore = morphoVaultStrategy.stateNav(MORPHO_VAULT_STATE_ID);

        vm.expectCall(morphoVault, abi.encodeWithSelector(IMorphoVaultV2.forceDeallocate.selector));
        vm.prank(mockStrategyContainer);
        morphoVaultStrategy.exit(MAX_BPS, navBefore);

        assertEq(IERC4626(morphoVault).balanceOf(address(morphoVaultStrategy)), 0);
        _assertReceivedLessPenalty(positionAssets);
    }

    function test_ExitTarget_Partial_ForceDeallocatesFromRegistry() public {
        _enterStrategy();
        _setRegistry(_vaultRegistry(morphoVault));
        _drainVaultIdle();

        uint256 lpBefore = IERC4626(morphoVault).balanceOf(address(morphoVaultStrategy));
        uint256 navBefore = morphoVaultStrategy.stateNav(MORPHO_VAULT_STATE_ID);
        uint256 share = MAX_BPS / 2;
        uint256 lpToExit = lpBefore.mulDiv(share, MAX_BPS);
        uint256 exitedAssets = IERC4626(morphoVault).convertToAssets(lpToExit);
        uint256 maxNavDelta = navBefore.mulDiv(share, MAX_BPS).mulDiv(MAX_BPS + FORCE_DEALLOCATE_NAV_SLIPPAGE, MAX_BPS);

        vm.expectCall(morphoVault, abi.encodeWithSelector(IMorphoVaultV2.forceDeallocate.selector));
        vm.prank(mockStrategyContainer);
        morphoVaultStrategy.exit(share, maxNavDelta);

        // The exiting share pays the penalty: the shares that stay are untouched
        assertEq(IERC4626(morphoVault).balanceOf(address(morphoVaultStrategy)), lpBefore - lpToExit);
        _assertReceivedLessPenalty(exitedAssets);
    }

    function test_EmergencyExit_ForceDeallocatesFromRegistry() public {
        _enterStrategy();
        _setRegistry(_vaultRegistry(morphoVault));
        uint256 positionAssets = _drainVaultIdle();

        uint256 navBefore = morphoVaultStrategy.stateNav(MORPHO_VAULT_STATE_ID);
        uint256 minNavDelta = navBefore.mulDiv(MAX_BPS - FORCE_DEALLOCATE_NAV_SLIPPAGE, MAX_BPS);

        vm.prank(roles.emergencyExecutor);
        morphoVaultStrategy.emergencyExit(UNDERLYING_ASSET_STATE_ID, MAX_BPS, minNavDelta);

        assertEq(morphoVaultStrategy.currentStateId(), UNDERLYING_ASSET_STATE_ID);
        assertEq(IERC4626(morphoVault).balanceOf(address(morphoVaultStrategy)), 0);
        _assertReceivedLessPenalty(positionAssets);
    }

    function test_ExitTarget_Full_NoShortfallSkipsForceDeallocate() public {
        _enterStrategy();
        _setRegistry(_vaultRegistry(morphoVault));

        uint256 navBefore = morphoVaultStrategy.stateNav(MORPHO_VAULT_STATE_ID);

        vm.expectCall(morphoVault, abi.encodeWithSelector(IMorphoVaultV2.forceDeallocate.selector), 0);
        vm.prank(mockStrategyContainer);
        morphoVaultStrategy.exit(MAX_BPS, navBefore);

        assertEq(IERC4626(morphoVault).balanceOf(address(morphoVaultStrategy)), 0);
    }

    function testRevert_Exit_NotEnoughLiquidityToExit() public {
        _enterStrategy();
        _drainVaultIdle();

        uint256 navBefore = morphoVaultStrategy.stateNav(MORPHO_VAULT_STATE_ID);

        vm.expectRevert(IMorphoVault.NotEnoughLiquidityToExit.selector);
        vm.prank(mockStrategyContainer);
        morphoVaultStrategy.exit(MAX_BPS, navBefore);
    }

    /* Helpers */

    function _strategy() internal view returns (IMorphoVault) {
        return IMorphoVault(address(morphoVaultStrategy));
    }

    function _setRegistry(IMorphoVault.AdapterMarket[] memory registry) internal {
        vm.prank(registryManager);
        _strategy().updateAdapterAndMarketRegistry(registry);
    }

    /// @dev Every market of every adapter of `vault`, adapter by adapter.
    function _vaultRegistry(address vault) internal view returns (IMorphoVault.AdapterMarket[] memory registry) {
        address adapter = IMorphoVaultV2Allocation(vault).adapters(0);
        uint256 length = IMorphoMarketAdapterMarkets(adapter).marketIdsLength();
        registry = new IMorphoVault.AdapterMarket[](length);
        for (uint256 i = 0; i < length; ++i) {
            registry[i] = IMorphoVault.AdapterMarket(adapter, IMorphoMarketAdapterMarkets(adapter).marketIds(i));
        }
    }

    /// @dev Allocates the vault's idle assets into its markets as its allocator, leaving the vault unable to
    ///      pay the strategy out without force deallocation. Halves an allocation the vault's caps reject.
    /// @return positionAssets The strategy's position in underlying assets.
    function _drainVaultIdle() internal returns (uint256 positionAssets) {
        assertTrue(IMorphoVaultV2Allocation(morphoVault).isAllocator(MORPHO_SENTORA_ALLOCATOR));
        IMorphoVault.AdapterMarket[] memory registry = _vaultRegistry(morphoVault);
        uint256 dust = 10 ** uint256(IERC20Metadata(underlyingAsset).decimals());

        vm.startPrank(MORPHO_SENTORA_ALLOCATOR);
        for (uint256 i = 0; i < registry.length; ++i) {
            bytes memory marketParams = _marketParams(registry[i].marketId);
            uint256 amount = IERC20(underlyingAsset).balanceOf(morphoVault);
            while (amount > dust) {
                try IMorphoVaultV2Allocation(morphoVault).allocate(registry[i].adapter, marketParams, amount) {
                    amount = IERC20(underlyingAsset).balanceOf(morphoVault);
                } catch {
                    amount /= 2;
                }
            }
        }
        vm.stopPrank();

        positionAssets =
            IERC4626(morphoVault).convertToAssets(IERC4626(morphoVault).balanceOf(address(morphoVaultStrategy)));
        assertLt(IERC20(underlyingAsset).balanceOf(morphoVault), positionAssets, "vault idle still covers exit");
    }

    function _marketParams(bytes32 marketId) internal view returns (bytes memory) {
        (address loanToken, address collateralToken, address oracle, address irm, uint256 lltv) =
            IMorphoCore(MORPHO_CORE).idToMarketParams(marketId);
        return abi.encode(loanToken, collateralToken, oracle, irm, lltv);
    }

    /// @dev The strategy received `exitedAssets` less at most the force-deallocation penalty.
    function _assertReceivedLessPenalty(uint256 exitedAssets) internal view {
        uint256 received = IERC20(underlyingAsset).balanceOf(address(morphoVaultStrategy));
        assertLe(received, exitedAssets);
        assertGe(received, exitedAssets.mulDiv(MAX_BPS - FORCE_DEALLOCATE_NAV_SLIPPAGE, MAX_BPS));
    }
}
