// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Severity} from "./ISapperBountyPot.sol";

/// @dev A dispute ballot: keep the rated severity, lower it to a named severity, or reject the
/// finding as a duplicate of a known issue.
enum Ruling {
    Keep,
    Lower,
    Duplicate
}

interface ISapperCheckerNet {
    function openRound(bytes32 findingId, uint8 n, address[] calldata exclude, bool restrict) external;
    function openVote(bytes32 findingId, Severity rated, Ruling claim, Severity claimed, address[] calldata exclude)
        external
        returns (bool requested);
    function consensusCheckers(bytes32 findingId) external view returns (address[] memory);
    function stakeToken() external view returns (IERC20);
}
