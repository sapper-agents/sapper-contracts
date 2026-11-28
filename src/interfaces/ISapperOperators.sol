// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ISapperOperators {
    function isOpen(address target, uint64 chainId) external view returns (bool);
}
