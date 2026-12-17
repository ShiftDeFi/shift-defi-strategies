// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface IMorphoVault {
    // ---- Structs ----

    struct AdapterMarket {
        address adapter;
        bytes32 marketId;
    }

    struct ForceDeallocateLocalVars {
        address morphoVaultCached;
        address underlyingAssetCached;
        address penaltyAdapter;
        uint256 penalty;
        uint256 liquidity;
        address liquidityAdapter;
        bytes32 liquidityMarketId;
        uint256 liquidityMarketAvailable;
        uint256 needToDeallocate;
        address adapter;
        bytes32 marketId;
        uint256 freeLiquidity;
    }

    struct AutomaticHarvestLocalVars {
        address morphoVaultCached;
        address underlyingAssetCached;
        uint256 rewardTokensLength;
        uint256 accruedAssetsValue;
        uint256 accruedVaultTokens;
        uint256 vaultTokensToTreasury;
        uint256 lpAmountBefore;
        uint256 reinvestLpDelta;
        uint256 feeFromReinvest;
        uint256 currentAssetsValue;
        uint256 lastAssetsValueCached;
    }

    struct ManualClaimLocalVars {
        address morphoVaultCached;
        address underlyingAssetCached;
        address strategyContainerCached;
        uint256 rewardTokensLength;
        address treasury;
        uint256 feePct;
        uint256 accruedAssetsValue;
        uint256 accruedVaultTokens;
        uint256 vaultTokensToTreasury;
        uint256 lpAmountBefore;
        address[] users;
        uint256 reinvestLpDelta;
        uint256 feeFromReinvest;
        uint256 currentAssetsValue;
        uint256 lastAssetsValueCached;
    }

    // ---- Events ----

    event RewardTokensUpdated(address[] rewardTokens);
    event AdapterAndMarketRegistryUpdated();

    // ---- Errors ----

    error RewardTokenMatchesUnderlyingAsset();
    error RewardTokenMatchesMorphoVault();
    error NotEnoughLiquidityToExit();
    error AdapterNotFromFactory(address adapter);
    error AdapterNotEnabledOnVault(address adapter);
    error InvalidMarketId();

    // ---- Functions ----

    /// @notice Returns the reward tokens
    /// @return The addresses of the reward tokens
    function getRewardTokens() external view returns (address[] memory);

    /// @notice Sets the reward tokens. Only callabe by role HARVEST_MANAGER_ROLE
    /// @param _rewardTokens The addresses of the reward tokens
    function setRewardTokens(address[] memory _rewardTokens) external;

    /// @notice Manually claims the rewards. Only callable by role MERKLE_CLAIMER_ROLE
    /// @dev Underlying asset claimed via manual claim is instantly reinvested,
    ///      other reward tokens are reinvested during standard harvest
    /// @param tokens The addresses of the tokens
    /// @param amounts The amounts of the tokens
    /// @param proofs The proofs of the merkle proofs
    function manualClaim(address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata proofs) external;

    /// @notice Returns the adapters and markets exit force-deallocates from, in the order it uses them.
    /// @return The registry entries; adapter and market indices are array positions.
    function adapterAndMarketRegistry() external view returns (AdapterMarket[] memory);

    /// @notice Replaces the registry, preserving input order. Only callable by role REGISTRY_MANAGER_ROLE
    /// @dev Every adapter must come from the Morpho adapter factory and be enabled on the vault, and every
    ///      market's loan token must be the underlying asset. An empty array clears the registry.
    /// @param newRegistry The adapters and markets, in the order exit force-deallocates from them.
    function updateAdapterAndMarketRegistry(AdapterMarket[] calldata newRegistry) external;
}
