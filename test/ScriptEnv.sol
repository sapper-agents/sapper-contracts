// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Settings} from "../script/Settings.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {DeployBoost} from "../script/DeployBoost.s.sol";
import {DeployFixBond} from "../script/DeployFixBond.s.sol";
import {DeployJobs} from "../script/DeployJobs.s.sol";
import {DeploySafe} from "../script/DeploySafe.s.sol";

/// Forge shares one environment between tests running side by side, so a script made with a prefix reads every
/// setting from `<prefix><setting>` and no other test can change it underneath.
abstract contract Prefixed is Settings {
    string private _prefix;

    constructor(string memory prefix) {
        _prefix = prefix;
    }

    function _var(string memory setting) internal view virtual override returns (string memory) {
        return string.concat(_prefix, setting);
    }
}

contract PrefixedDeploy is Deploy, Prefixed {
    constructor(string memory prefix) Prefixed(prefix) {}

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }
}

contract PrefixedBoost is DeployBoost, Prefixed {
    constructor(string memory prefix) Prefixed(prefix) {}

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }
}

contract PrefixedFixBond is DeployFixBond, Prefixed {
    constructor(string memory prefix) Prefixed(prefix) {}

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }
}

contract PrefixedJobs is DeployJobs, Prefixed {
    constructor(string memory prefix) Prefixed(prefix) {}

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }
}

contract PrefixedSafe is DeploySafe, Prefixed {
    constructor(string memory prefix) Prefixed(prefix) {}

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }
}

abstract contract ScriptEnv is Test {
    bytes4 constant CHEATCODE_ERROR = bytes4(keccak256("CheatcodeError(string)"));

    /// A prefix for the scripts' settings that no other test uses, with DEPLOYMENTS_DIR set to
    /// out/test-deployments/<dir>, so the test's deployment files never replace a real record.
    function _isolated(string memory dir) internal returns (string memory prefix) {
        prefix = string.concat(dir, ":");
        _setEnv(prefix, "DEPLOYMENTS_DIR", string.concat("out/test-deployments/", dir));
    }

    function _readDeployment(string memory dir, string memory file) internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/out/test-deployments/", dir, "/", file));
    }

    function _setEnv(string memory prefix, string memory setting, string memory value) internal {
        vm.setEnv(string.concat(prefix, setting), value);
    }

    /// Runs `data` on `script`, which has to fail on a cheatcode, and returns the cheatcode's message.
    function _cheatcodeFailure(address script, bytes memory data) internal returns (string memory) {
        (bool ok, bytes memory err) = script.call(data);
        assertFalse(ok, "the script ran");
        assertEq(bytes4(err), CHEATCODE_ERROR, "not a cheatcode failure");
        return this.messageOf(err);
    }

    function messageOf(bytes calldata err) external pure returns (string memory) {
        return abi.decode(err[4:], (string));
    }
}
