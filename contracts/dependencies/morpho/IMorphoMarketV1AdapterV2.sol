// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Morpho market adapter view used to estimate a vault's supplied assets.
interface IMorphoMarketV1AdapterV2 {
    function expectedSupplyAssets(bytes32 marketId) external view returns (uint256);
}
