// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IStrategyContainer} from "@shift-defi/core/interfaces/IStrategyContainer.sol";
import {StrategyTemplate} from "@shift-defi/core/StrategyTemplate.sol";
import {Errors} from "@shift-defi/core/libraries/Errors.sol";

import {IMorphoVault} from "../interfaces/IMorphoVault.sol";

import {IAngleMerkleDistributor} from "../dependencies/angle/IAngleMerkleDistributor.sol";
import {IMorphoCore} from "../dependencies/morpho/IMorphoCore.sol";
import {IMorphoMarketV1AdapterV2} from "../dependencies/morpho/IMorphoMarketV1AdapterV2.sol";
import {IMorphoMarketV1AdapterV2Factory} from "../dependencies/morpho/IMorphoMarketV1AdapterV2Factory.sol";
import {IMorphoVaultV2} from "../dependencies/morpho/IMorphoVaultV2.sol";

contract MorphoVault is AccessControlUpgradeable, StrategyTemplate, IMorphoVault {
    using Math for uint256;
    using SafeERC20 for IERC20;

    /// @notice State ID for the Morpho vault state (morpho vault)
    bytes32 internal constant MORPHO_VAULT_STATE_ID = keccak256("MORPHO_VAULT_STATE_ID");

    /// @notice State ID for the underlying asset state (holding the asset directly)
    bytes32 internal constant UNDERLYING_ASSET_STATE_ID = keccak256("UNDERLYING_ASSET_STATE_ID");

    /// @notice Role for the Merkle claimer
    bytes32 private constant MERKLE_CLAIMER_ROLE = keccak256("MERKLE_CLAIMER_ROLE");

    /// @notice Role allowed to update the adapter and market registry
    bytes32 private constant REGISTRY_MANAGER_ROLE = keccak256("REGISTRY_MANAGER_ROLE");

    /// @dev Scale of the Morpho vault's `forceDeallocatePenalty` (WAD)
    uint256 private constant FORCE_DEALLOCATE_PENALTY_SCALE = 1e18;

    /// @notice Morpho Blue core holding the vault adapters' markets
    IMorphoCore public immutable MORPHO_CORE;

    /// @notice Morpho market adapter factory used to verify adapters
    IMorphoMarketV1AdapterV2Factory public immutable MORPHO_ADAPTER_FACTORY;

    /// @notice The Morpho vault address
    address public morphoVault;

    /// @notice The underlying asset address
    address public underlyingAsset;

    /// @notice The address of the Morpho Merkle distributor contract
    address public merkleDistributor;

    /// @notice The addresses of the reward tokens
    address[] internal rewardTokens;

    /// @notice The last recorded value of vault token amount * share price
    uint256 public lastAssetsValue;

    /// @notice The adapters and markets exit force-deallocates from, in order
    AdapterMarket[] internal adapterMarkets;

    struct SlippageParams {
        uint256 enterMaxSlippage;
        uint256 exitMaxSlippage;
        uint256 emergencyExitMaxSlippage;
    }

    /// @dev Chain-wide Morpho addresses are immutables so that upgrading a live proxy needs no reinitializer.
    /// @param morphoCore The Morpho Blue core address
    /// @param adapterFactory The Morpho market adapter factory address
    constructor(address morphoCore, address adapterFactory) {
        require(morphoCore != address(0), Errors.ZeroAddress());
        require(adapterFactory != address(0), Errors.ZeroAddress());
        MORPHO_CORE = IMorphoCore(morphoCore);
        MORPHO_ADAPTER_FACTORY = IMorphoMarketV1AdapterV2Factory(adapterFactory);
        _disableInitializers();
    }

    /// @notice Initializes the MorphoVaultStrategy contract
    /// @dev Sets up the Morpho vault, underlying asset, reward tokens, and configures the strategy states
    /// @param strategyContainer The address of the strategy container contract
    /// @param defaultAdmin The address of the default admin
    /// @param merkleClaimer The address of the Merkle claimer
    /// @param _morphoVault The address of the Morpho vault
    /// @param _merkleDistributor The address of the Merkle distributor
    /// @param _rewardTokens The addresses of the reward tokens
    /// @param slippageParams The slippage parameters

    function initialize(
        address strategyContainer,
        address defaultAdmin,
        address merkleClaimer,
        address _morphoVault,
        address _merkleDistributor,
        address[] calldata _rewardTokens,
        SlippageParams calldata slippageParams
    ) external initializer {
        __AccessControl_init();

        __StrategyTemplate_init(
            strategyContainer,
            slippageParams.enterMaxSlippage,
            slippageParams.exitMaxSlippage,
            slippageParams.emergencyExitMaxSlippage
        );

        require(defaultAdmin != address(0), Errors.ZeroAddress());
        _grantRole(DEFAULT_ADMIN_ROLE, defaultAdmin);
        require(merkleClaimer != address(0), Errors.ZeroAddress());
        _grantRole(MERKLE_CLAIMER_ROLE, merkleClaimer);

        require(_morphoVault != address(0), Errors.ZeroAddress());
        morphoVault = _morphoVault;
        underlyingAsset = IERC4626(morphoVault).asset();

        require(_merkleDistributor != address(0), Errors.ZeroAddress());
        merkleDistributor = _merkleDistributor;

        _setRewardTokens(_rewardTokens);

        _setState(UNDERLYING_ASSET_STATE_ID, false, false, true, 0);
        _setState(MORPHO_VAULT_STATE_ID, true, true, false, 1);
    }

    /// @inheritdoc IMorphoVault
    function getRewardTokens() external view override returns (address[] memory) {
        return rewardTokens;
    }

    /// @inheritdoc IMorphoVault
    function setRewardTokens(address[] memory _rewardTokens) external onlyStrategyContainerOrHarvestManager {
        _setRewardTokens(_rewardTokens);
    }

    /// @inheritdoc IMorphoVault
    function adapterAndMarketRegistry() external view returns (AdapterMarket[] memory) {
        return adapterMarkets;
    }

    /// @inheritdoc IMorphoVault
    function updateAdapterAndMarketRegistry(
        AdapterMarket[] calldata newRegistry
    ) external onlyRole(REGISTRY_MANAGER_ROLE) {
        delete adapterMarkets;

        address morphoVaultCached = morphoVault;
        address underlyingAssetCached = underlyingAsset;
        uint256 length = newRegistry.length;
        for (uint256 i = 0; i < length; ++i) {
            address adapter = newRegistry[i].adapter;
            bytes32 marketId = newRegistry[i].marketId;
            _requireMarketAdapter(adapter);
            require(IMorphoVaultV2(morphoVaultCached).isAdapter(adapter), AdapterNotEnabledOnVault(adapter));
            (address loanToken, , , , ) = MORPHO_CORE.idToMarketParams(marketId);
            require(loanToken == underlyingAssetCached, InvalidMarketId());
            adapterMarkets.push(AdapterMarket(adapter, marketId));
        }
        emit AdapterAndMarketRegistryUpdated();
    }

    function _setRewardTokens(address[] memory _rewardTokens) private {
        uint256 rewardTokensLength = _rewardTokens.length;
        address underlyingAssetCached = underlyingAsset;
        address morphoVaultCached = morphoVault;

        for (uint256 i = 0; i < rewardTokensLength; ++i) {
            require(_rewardTokens[i] != address(0), Errors.ZeroAddress());
            require(_rewardTokens[i] != underlyingAssetCached, RewardTokenMatchesUnderlyingAsset());
            require(_rewardTokens[i] != morphoVaultCached, RewardTokenMatchesMorphoVault());
        }

        rewardTokens = _rewardTokens;
        emit RewardTokensUpdated(_rewardTokens);
    }

    function stateNav(bytes32 stateId) public view override returns (uint256) {
        if (stateId == UNDERLYING_ASSET_STATE_ID) {
            return _underlyingAssetNav();
        } else if (stateId == MORPHO_VAULT_STATE_ID) {
            return _morphoVaultNav();
        } else if (stateId == NO_ALLOCATION_STATE_ID) {
            return 0;
        } else {
            revert StateNotFound(stateId);
        }
    }

    function _underlyingAssetNav() private view returns (uint256) {
        address underlyingAssetCached = underlyingAsset;
        return getTokenAmountInNotion(underlyingAssetCached, IERC20(underlyingAssetCached).balanceOf(address(this)));
    }

    function _morphoVaultNav() private view returns (uint256) {
        address morphoVaultCached = morphoVault;
        uint256 lpAmount = IERC4626(morphoVaultCached).balanceOf(address(this));
        uint256 underlyingAssetAmount = IERC4626(morphoVaultCached).convertToAssets(lpAmount);
        return getTokenAmountInNotion(underlyingAsset, underlyingAssetAmount);
    }

    function _enterTarget() internal override {
        _enterMorphoVault();
    }

    function _enterState(bytes32 stateId) internal override {
        if (stateId == MORPHO_VAULT_STATE_ID) {
            _enterMorphoVault();
        } else {
            revert StateNotFound(stateId);
        }
    }

    function _enterMorphoVault() private {
        address underlyingAssetCached = underlyingAsset;
        address morphoVaultCached = morphoVault;

        uint256 enterAmount = IERC20(underlyingAssetCached).balanceOf(address(this));

        if (enterAmount == 0) {
            return;
        }

        IERC20(underlyingAssetCached).safeIncreaseAllowance(morphoVaultCached, enterAmount);
        IERC4626(morphoVaultCached).deposit(enterAmount, address(this));

        lastAssetsValue = IERC4626(morphoVaultCached).convertToAssets(
            IERC4626(morphoVaultCached).balanceOf(address(this))
        );
    }

    function _exitTarget(uint256 share) internal override {
        _exitMorphoVault(share);
    }

    function _exitFromState(bytes32 stateId, uint256 share) internal override {
        if (stateId == MORPHO_VAULT_STATE_ID) {
            _exitMorphoVault(share);
        } else {
            revert StateNotFound(stateId);
        }
    }

    function _exitMorphoVault(uint256 share) private {
        address morphoVaultCached = morphoVault;

        uint256 lpAmount = IERC4626(morphoVaultCached).balanceOf(address(this));
        uint256 lpToWithdraw = lpAmount.mulDiv(share, MAX_BPS);

        if (lpToWithdraw == 0) {
            return;
        }

        lpToWithdraw = _forceDeallocateIfNeeded(morphoVaultCached, lpToWithdraw);
        IERC4626(morphoVaultCached).redeem(lpToWithdraw, address(this), address(this));

        lastAssetsValue = IERC4626(morphoVaultCached).convertToAssets(
            IERC4626(morphoVaultCached).balanceOf(address(this))
        );
    }

    /// @dev Tops up the vault's withdrawable liquidity by force-deallocating from the registry, in order.
    /// @return `lpToWithdraw` less the shares burnt as force-deallocation penalties.
    function _forceDeallocateIfNeeded(address morphoVaultCached, uint256 lpToWithdraw) private returns (uint256) {
        address underlyingAssetCached = underlyingAsset;

        if (_calculateNeedToDeallocate(morphoVaultCached, underlyingAssetCached, lpToWithdraw, 0) == 0) {
            return lpToWithdraw;
        }

        (address liquidityAdapter, bytes32 liquidityMarketId, uint256 liquidityMarketAvailable) = _getLiquidityMarket(
            morphoVaultCached
        );
        uint256 needToDeallocate = _calculateNeedToDeallocate(
            morphoVaultCached,
            underlyingAssetCached,
            lpToWithdraw,
            liquidityMarketAvailable
        );

        address penaltyAdapter;
        uint256 penalty;
        uint256 registryLength = adapterMarkets.length;
        for (uint256 i = 0; i < registryLength && needToDeallocate > 0; ++i) {
            address adapter = adapterMarkets[i].adapter;
            bytes32 marketId = adapterMarkets[i].marketId;
            if (adapter == liquidityAdapter && marketId == liquidityMarketId) continue;

            uint256 freeLiquidity = _calculateMarketLiquidityAvailable(adapter, marketId);
            if (freeLiquidity == 0) continue;

            if (adapter != penaltyAdapter) {
                penaltyAdapter = adapter;
                penalty = IMorphoVaultV2(morphoVaultCached).forceDeallocatePenalty(adapter);
            }
            lpToWithdraw -= _forceDeallocateMarket(
                morphoVaultCached,
                adapter,
                marketId,
                freeLiquidity,
                needToDeallocate,
                penalty
            );

            if (marketId == liquidityMarketId) {
                liquidityMarketAvailable = _calculateMarketLiquidityAvailable(liquidityAdapter, liquidityMarketId);
            }
            needToDeallocate = _calculateNeedToDeallocate(
                morphoVaultCached,
                underlyingAssetCached,
                lpToWithdraw,
                liquidityMarketAvailable
            );
        }
        require(needToDeallocate == 0, NotEnoughLiquidityToExit());
        return lpToWithdraw;
    }

    /// @return penaltyShares The vault shares burnt as the force-deallocation penalty.
    function _forceDeallocateMarket(
        address morphoVaultCached,
        address adapter,
        bytes32 marketId,
        uint256 freeLiquidity,
        uint256 needToDeallocate,
        uint256 penalty
    ) private returns (uint256 penaltyShares) {
        uint256 assetsToDeallocate = Math.min(
            freeLiquidity,
            Math.mulDiv(
                needToDeallocate,
                FORCE_DEALLOCATE_PENALTY_SCALE,
                FORCE_DEALLOCATE_PENALTY_SCALE + penalty,
                Math.Rounding.Ceil
            )
        );
        return
            IMorphoVaultV2(morphoVaultCached).forceDeallocate(
                adapter,
                _encodeMarketParams(marketId),
                assetsToDeallocate,
                address(this)
            );
    }

    /// @return Underlying assets the vault still lacks to pay `liquidity` shares out.
    function _calculateNeedToDeallocate(
        address morphoVaultCached,
        address underlyingAssetCached,
        uint256 liquidity,
        uint256 liquidityMarketAvailable
    ) private view returns (uint256) {
        uint256 positionSize = IERC4626(morphoVaultCached).convertToAssets(liquidity);
        uint256 vaultAvailableLiquidity = IERC20(underlyingAssetCached).balanceOf(morphoVaultCached) +
            liquidityMarketAvailable;
        return positionSize > vaultAvailableLiquidity ? positionSize - vaultAvailableLiquidity : 0;
    }

    /// @dev Reverts if the vault's liquidity adapter is not a Morpho market adapter.
    function _getLiquidityMarket(
        address morphoVaultCached
    ) private view returns (address adapter, bytes32 marketId, uint256 available) {
        adapter = IMorphoVaultV2(morphoVaultCached).liquidityAdapter();
        if (adapter == address(0)) return (adapter, marketId, available);
        _requireMarketAdapter(adapter);

        marketId = keccak256(IMorphoVaultV2(morphoVaultCached).liquidityData());
        available = _calculateMarketLiquidityAvailable(adapter, marketId);
    }

    /// @return availableLiquidity The vault's assets in the market that the market can pay out now.
    function _calculateMarketLiquidityAvailable(
        address adapter,
        bytes32 marketId
    ) private view returns (uint256 availableLiquidity) {
        uint256 marketPosition = IMorphoMarketV1AdapterV2(adapter).expectedSupplyAssets(marketId);
        (uint128 totalSupplyAssets, , uint128 totalBorrowAssets, , , ) = MORPHO_CORE.market(marketId);
        uint256 freeLiquidity = uint256(totalSupplyAssets) - uint256(totalBorrowAssets);
        return Math.min(marketPosition, freeLiquidity);
    }

    function _requireMarketAdapter(address adapter) private view {
        require(MORPHO_ADAPTER_FACTORY.isMorphoMarketV1AdapterV2(adapter), AdapterNotFromFactory(adapter));
    }

    function _encodeMarketParams(bytes32 marketId) private view returns (bytes memory) {
        (address loanToken, address collateralToken, address oracle, address irm, uint256 lltv) = MORPHO_CORE
            .idToMarketParams(marketId);
        return abi.encode(loanToken, collateralToken, oracle, irm, lltv);
    }

    function _emergencyExit(bytes32 toStateId, uint256 share) internal override {
        if (toStateId == UNDERLYING_ASSET_STATE_ID) {
            _exitMorphoVault(share);
        } else {
            revert StateNotFound(toStateId);
        }
    }

    function _calculateAccruedAssetsValue(uint256 lastAssetsValueCached) private view returns (uint256) {
        address morphoVaultCached = morphoVault;
        uint256 currentAssetsValue = IERC4626(morphoVaultCached).convertToAssets(
            IERC4626(morphoVaultCached).balanceOf(address(this))
        );

        if (currentAssetsValue > lastAssetsValueCached) {
            return currentAssetsValue - lastAssetsValueCached;
        }

        return 0;
    }

    function _harvest(bytes32 _stateId, address _treasury, uint256 _feePct) internal override {
        AutomaticHarvestLocalVars memory vars;

        vars.morphoVaultCached = morphoVault;
        vars.underlyingAssetCached = underlyingAsset;
        vars.rewardTokensLength = rewardTokens.length;

        // Cached before reinvesting: `_enterMorphoVault` overwrites `lastAssetsValue` with the pre-fee value
        vars.lastAssetsValueCached = lastAssetsValue;
        vars.accruedAssetsValue = _calculateAccruedAssetsValue(vars.lastAssetsValueCached);

        if (vars.accruedAssetsValue > 0) {
            vars.accruedVaultTokens = IERC4626(vars.morphoVaultCached).convertToShares(vars.accruedAssetsValue);
            vars.vaultTokensToTreasury = vars.accruedVaultTokens.mulDiv(_feePct, MAX_BPS);
        }

        if (_stateId == MORPHO_VAULT_STATE_ID) {
            for (uint256 i = 0; i < vars.rewardTokensLength; i++) {
                _swapToInputTokens(rewardTokens[i], vars.underlyingAssetCached, 0, false);
            }

            vars.lpAmountBefore = IERC4626(vars.morphoVaultCached).balanceOf(address(this));
            _enterMorphoVault();
            vars.reinvestLpDelta = IERC4626(vars.morphoVaultCached).balanceOf(address(this)) - vars.lpAmountBefore;

            if (vars.reinvestLpDelta > 0) {
                vars.feeFromReinvest = vars.reinvestLpDelta.mulDiv(_feePct, MAX_BPS);
                if (vars.feeFromReinvest > 0) {
                    vars.vaultTokensToTreasury += vars.feeFromReinvest;
                }
            }
        }

        if (vars.vaultTokensToTreasury > 0) {
            IERC20(vars.morphoVaultCached).safeTransfer(_treasury, vars.vaultTokensToTreasury);
        }

        vars.currentAssetsValue = IERC4626(vars.morphoVaultCached).convertToAssets(
            IERC4626(vars.morphoVaultCached).balanceOf(address(this))
        );

        lastAssetsValue = Math.max(vars.currentAssetsValue, vars.lastAssetsValueCached);
    }

    /// @inheritdoc IMorphoVault
    function manualClaim(
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes32[][] calldata proofs
    ) external nonReentrant onlyRole(MERKLE_CLAIMER_ROLE) {
        require(!isNavResolutionMode(), NavResolutionModeActivated());

        ManualClaimLocalVars memory vars;

        vars.morphoVaultCached = morphoVault;
        vars.underlyingAssetCached = underlyingAsset;
        vars.strategyContainerCached = _strategyContainer;

        vars.rewardTokensLength = tokens.length;

        vars.treasury = IStrategyContainer(vars.strategyContainerCached).treasury();
        require(vars.treasury != address(0), Errors.ZeroAddress());

        vars.feePct = IStrategyContainer(vars.strategyContainerCached).feePct();

        // Cached before reinvesting: `_enterMorphoVault` overwrites `lastAssetsValue` with the pre-fee value
        vars.lastAssetsValueCached = lastAssetsValue;
        vars.accruedAssetsValue = _calculateAccruedAssetsValue(vars.lastAssetsValueCached);
        if (vars.accruedAssetsValue > 0) {
            vars.accruedVaultTokens = IERC4626(vars.morphoVaultCached).convertToShares(vars.accruedAssetsValue);
            vars.vaultTokensToTreasury = vars.accruedVaultTokens.mulDiv(vars.feePct, MAX_BPS);
        }

        vars.lpAmountBefore = IERC4626(vars.morphoVaultCached).balanceOf(address(this));

        vars.users = new address[](1);
        vars.users[0] = address(this);

        IAngleMerkleDistributor(merkleDistributor).claim(vars.users, tokens, amounts, proofs);

        if (currentStateId() == MORPHO_VAULT_STATE_ID) {
            for (uint256 i = 0; i < vars.rewardTokensLength; i++) {
                if (tokens[i] == vars.underlyingAssetCached) {
                    _enterMorphoVault();
                    break;
                }
            }

            vars.reinvestLpDelta = IERC4626(vars.morphoVaultCached).balanceOf(address(this)) - vars.lpAmountBefore;

            if (vars.reinvestLpDelta > 0) {
                vars.feeFromReinvest = vars.reinvestLpDelta.mulDiv(vars.feePct, MAX_BPS);
                if (vars.feeFromReinvest > 0) {
                    vars.vaultTokensToTreasury += vars.feeFromReinvest;
                }
            }
        }

        if (vars.vaultTokensToTreasury > 0) {
            IERC20(vars.morphoVaultCached).safeTransfer(vars.treasury, vars.vaultTokensToTreasury);
        }

        vars.currentAssetsValue = IERC4626(vars.morphoVaultCached).convertToAssets(
            IERC4626(vars.morphoVaultCached).balanceOf(address(this))
        );

        lastAssetsValue = Math.max(vars.currentAssetsValue, vars.lastAssetsValueCached);
    }
}
