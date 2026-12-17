// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MorphoVaultBase} from "./MorphoVaultBase.t.sol";
import {MorphoVaultEmergencyExitTest} from "./MorphoVault.EmergencyExit.t.sol";
import {MorphoVaultForceDeallocateTest} from "./MorphoVault.ForceDeallocate.t.sol";

contract MorphoVaultRlusdTest is MorphoVaultBase, MorphoVaultEmergencyExitTest, MorphoVaultForceDeallocateTest {
    function setUp() public override {
        morphoVault = MORPHO_SENTORA_RLUSD;
        super.setUp();
    }

    function _otherMorphoVault() internal pure override returns (address) {
        return MORPHO_SENTORA_PYUSD;
    }
}
