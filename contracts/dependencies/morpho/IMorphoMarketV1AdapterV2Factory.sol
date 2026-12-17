// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Morpho market adapter factory view used to verify adapter provenance.
interface IMorphoMarketV1AdapterV2Factory {
    function isMorphoMarketV1AdapterV2(address account) external view returns (bool);
}
