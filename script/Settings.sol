// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";

/// @notice How the deploy scripts read their settings. An optional setting that is unset takes its default; one that
/// is set has to parse as its type, so a typo stops the deploy. `vm.envOr` would return the default instead.
abstract contract Settings is Script {
    error MissingSetting(string setting);

    function _envAddress(string memory setting) internal view returns (address) {
        return vm.envAddress(_required(setting));
    }

    function _envAddresses(string memory setting) internal view returns (address[] memory) {
        return vm.envAddress(_required(setting), ",");
    }

    function _envOr(string memory setting, address byDefault) internal view returns (address) {
        string memory name = _var(setting);
        return vm.envExists(name) ? vm.envAddress(name) : byDefault;
    }

    function _envOr(string memory setting, uint256 byDefault) internal view returns (uint256) {
        string memory name = _var(setting);
        return vm.envExists(name) ? vm.envUint(name) : byDefault;
    }

    function _envOr(string memory setting, bool byDefault) internal view returns (bool) {
        string memory name = _var(setting);
        return vm.envExists(name) ? vm.envBool(name) : byDefault;
    }

    function _envOr(string memory setting, string memory byDefault) internal view returns (string memory) {
        string memory name = _var(setting);
        return vm.envExists(name) ? vm.envString(name) : byDefault;
    }

    /// @dev Comma-separated. Every entry has to be a full address; an empty value is an empty list.
    function _envOr(string memory setting, address[] memory byDefault) internal view returns (address[] memory) {
        string memory name = _var(setting);
        return vm.envExists(name) ? vm.envAddress(name, ",") : byDefault;
    }

    /// @dev Where deployment files are read and written: DEPLOYMENTS_DIR under the project root, `deployments` by
    /// default.
    function _deployments() internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/", _envOr("DEPLOYMENTS_DIR", string("deployments")));
    }

    /// @dev `<deployments>/<DEPLOYMENT_NAME, or the chain id><suffix>`.
    function _deploymentFile(string memory suffix) internal view returns (string memory) {
        return string.concat(_deployments(), "/", _envOr("DEPLOYMENT_NAME", vm.toString(block.chainid)), suffix);
    }

    function _required(string memory setting) private view returns (string memory name) {
        name = _var(setting);
        if (!vm.envExists(name)) revert MissingSetting(setting);
    }

    /// @dev The variable a setting is read from. Forge shares one environment between tests running side by side,
    /// so tests read theirs under a prefix of their own.
    function _var(string memory setting) internal view virtual returns (string memory) {
        return setting;
    }
}
