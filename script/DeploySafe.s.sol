// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SafeTreasury} from "./SafeTreasury.sol";

/// @notice Deploys Sapper's treasury Safe on its own, for when it must exist before the suite (for example to
/// receive Montra's creator fees from launch). `--sig "predict()"` prints the address without sending anything.
contract DeploySafe is SafeTreasury {
    function run() external returns (address safe) {
        SafeConfig memory s = _safeConfig();
        vm.startBroadcast();
        safe = _ensureSafe(s);
        vm.stopBroadcast();
    }

    function predict() external view returns (address) {
        return _predictSafe(_safeConfig());
    }
}
