// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal Morpho vault V2 interface for force deallocation; ERC-4626 calls go through `IERC4626`.
interface IMorphoVaultV2 {
    /// @notice Forcibly deallocates liquidity from an adapter and market.
    /// @param adapter Address of the liquidity adapter to deallocate from.
    /// @param data Encoded adapter-specific parameters for deallocation.
    /// @param assets Amount of underlying assets to deallocate.
    /// @param onBehalf Address to deallocate assets on behalf of.
    /// @return penaltyShares Amount of shares deducted as a penalty for deallocation.
    function forceDeallocate(address adapter, bytes memory data, uint256 assets, address onBehalf)
        external
        returns (uint256 penaltyShares);

    /// @notice Returns the penalty for deallocating liquidity from an adapter.
    function forceDeallocatePenalty(address adapter) external view returns (uint256);

    /// @notice Returns whether `account` is an adapter enabled on the vault.
    function isAdapter(address account) external view returns (bool);

    /// @notice Adapter used for automatic liquidity allocation and withdrawal; may be zero.
    function liquidityAdapter() external view returns (address);

    /// @notice Encoded liquidity market parameters passed to the liquidity adapter.
    function liquidityData() external view returns (bytes memory);
}
