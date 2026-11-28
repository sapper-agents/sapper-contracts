// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice The settlement gate as SapperBoost reads it. Status and severity are raw values so a
/// gate that later appends a member can never make a read panic.
/// @dev `Finding` mirrors the gate's struct field for field. New fields may be appended to the
/// gate's struct; reordering or removing one breaks this reader.
interface ISapperFindings {
    struct Finding {
        address target;
        uint64 chainId;
        address client;
        uint64 forkBlock;
        address breakerOperator;
        uint8 status;
        uint8 severity;
        uint64 reviewEndsAt;
        uint256 agentId;
        bytes32 bundleHash;
        bytes32 resultHash;
        bytes32 rootCauseHash;
        address[] workers;
        uint16[] workerBps;
    }

    function finding(bytes32 findingId) external view returns (Finding memory);
    function payees(bytes32 findingId)
        external
        view
        returns (address[] memory workers, uint16[] memory workerBps, address[] memory checkers);
    function scope() external view returns (address);
}

/// @notice The scope registry's control check: true when `target` names `account` as its owner,
/// admin or default admin. It reads the target, so it only means something for a target on
/// this chain.
interface ISapperControl {
    function controls(address target, address account) external view returns (bool);
}
