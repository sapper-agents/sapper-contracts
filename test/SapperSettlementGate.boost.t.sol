// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";

/// Stands in for SapperBoost: it accepts a checkpoint only while the gate shows the finding Claimed.
contract RecordingBoost {
    SapperSettlementGate immutable gate;
    mapping(bytes32 => uint256) public checkpoints;

    constructor(SapperSettlementGate gate_) {
        gate = gate_;
    }

    function checkpoint(bytes32 findingId) external {
        require(msg.sender == address(gate), "not the gate");
        require(gate.status(findingId) == SapperSettlementGate.Status.Claimed, "not claimed");
        checkpoints[findingId]++;
    }
}

contract RevertingBoost {
    function checkpoint(bytes32) external pure {
        revert("down");
    }
}

/// With the hook set, a claim and its boost checkpoint are one transaction.
contract GateBoostHookTest is Fixture {
    bytes32 constant F1 = keccak256("finding one");

    event BoostSet(address boost);

    function test_claimCheckpointsInTheSameTransaction() public {
        RecordingBoost boost = new RecordingBoost(gate);
        vm.expectEmit(address(gate));
        emit BoostSet(address(boost));
        vm.prank(owner);
        gate.setBoost(address(boost));

        _claim(F1);
        assertEq(boost.checkpoints(F1), 1);
        assertEq(uint8(_status(F1)), uint8(SapperSettlementGate.Status.Claimed));
    }

    function test_withoutTheHookAClaimCallsNothing() public {
        RecordingBoost boost = new RecordingBoost(gate);
        _claim(F1);
        assertEq(gate.boost(), address(0));
        assertEq(boost.checkpoints(F1), 0);
    }

    function test_aFailingBoostNeverStopsAClaim() public {
        RevertingBoost down = new RevertingBoost();
        vm.prank(owner);
        gate.setBoost(address(down));
        _claim(F1);
        assertEq(uint8(_status(F1)), uint8(SapperSettlementGate.Status.Claimed));
    }

    function test_theHookCanBeSwitchedOffAgain() public {
        RecordingBoost boost = new RecordingBoost(gate);
        vm.startPrank(owner);
        gate.setBoost(address(boost));
        gate.setBoost(address(0));
        vm.stopPrank();
        _claim(F1);
        assertEq(boost.checkpoints(F1), 0);
    }

    function test_onlyTheOwnerSetsTheHook() public {
        vm.expectRevert();
        gate.setBoost(makeAddr("anyone"));
    }
}
