// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";

interface ISafeProxyFactory {
    function proxyCreationCode() external pure returns (bytes memory);
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy);
}

interface ISafe {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
}

/// @notice Sapper's treasury on Elysium: a Safe 1.4.1 (L2 singleton, canonical proxy factory and fallback
/// handler, all deployed on 99901) whose address follows from its owners, threshold and salt nonce, so it
/// can be named as a fee recipient before it exists.
/// Env: TREASURY_SAFE_OWNERS (comma-separated), TREASURY_SAFE_THRESHOLD (default 2), TREASURY_SAFE_SALT (default 0).
abstract contract SafeTreasury is Script {
    address public constant SAFE_L2 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    address public constant SAFE_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address public constant SAFE_FALLBACK_HANDLER = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;

    struct SafeConfig {
        address[] owners;
        uint256 threshold;
        uint256 salt;
    }

    error BadSafeConfig();
    error SafeMismatch(address safe);

    function _safeConfig() internal view returns (SafeConfig memory s) {
        s.owners = vm.envAddress("TREASURY_SAFE_OWNERS", ",");
        s.threshold = vm.envOr("TREASURY_SAFE_THRESHOLD", uint256(2));
        s.salt = vm.envOr("TREASURY_SAFE_SALT", uint256(0));
        if (s.threshold == 0 || s.threshold > s.owners.length) revert BadSafeConfig();
    }

    function _safeInitializer(SafeConfig memory s) internal pure returns (bytes memory) {
        return abi.encodeCall(
            ISafe.setup,
            (s.owners, s.threshold, address(0), "", SAFE_FALLBACK_HANDLER, address(0), 0, payable(address(0)))
        );
    }

    function _predictSafe(SafeConfig memory s) internal view returns (address) {
        bytes32 salt = keccak256(abi.encodePacked(keccak256(_safeInitializer(s)), s.salt));
        bytes memory code =
            abi.encodePacked(ISafeProxyFactory(SAFE_FACTORY).proxyCreationCode(), uint256(uint160(SAFE_L2)));
        return vm.computeCreate2Address(salt, keccak256(code), SAFE_FACTORY);
    }

    /// @dev Deploys the Safe unless it is already there; either way it must have exactly the configured
    /// owners and threshold.
    function _ensureSafe(SafeConfig memory s) internal returns (address safe) {
        safe = _predictSafe(s);
        if (safe.code.length == 0) {
            ISafeProxyFactory(SAFE_FACTORY).createProxyWithNonce(SAFE_L2, _safeInitializer(s), s.salt);
        }
        address[] memory owners = ISafe(safe).getOwners();
        if (ISafe(safe).getThreshold() != s.threshold || owners.length != s.owners.length) revert SafeMismatch(safe);
        for (uint256 i; i < owners.length; ++i) {
            if (owners[i] != s.owners[i]) revert SafeMismatch(safe);
        }
    }
}
