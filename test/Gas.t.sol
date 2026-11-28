// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {ISapperBountyPot, Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";

/// A settled finding and a disputed one that a Checker vote lowers, for a gas report:
/// `forge test --mc GasScenario --gas-report`.
contract GasScenario is Fixture {
    function test_gas() public {
        for (uint256 i = 3; i < 8; ++i) {
            checkers.push(_stake(string.concat("checker", vm.toString(i)), CHECKER_STAKE));
        }
        vm.prank(owner);
        gate.setBondTable(ISapperBountyPot.Table(500e6, 200e6, 50e6, 0));
        _fund(client, 20_000e6);
        bytes32 f = keccak256("f");
        _claim(f);
        _replay(f, true, RESULT);
        _rate(f, Severity.High, ROOT_CAUSE);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(f);

        bytes32 g = keccak256("g");
        _claim(g);
        _replay(g, true, RESULT);
        _rate(g, Severity.Critical, keccak256("other"));
        vm.prank(client);
        gate.dispute(g, Severity.Medium, bytes32(0), EVIDENCE);
        address[] memory v = _drawVote(g);
        for (uint256 i; i < v.length; ++i) {
            bytes32 c = net.voteCommitmentOf(g, v[i], Ruling.Lower, Severity.High, _salt(g, v[i]));
            vm.prank(v[i]);
            net.commitVote(g, c);
        }
        for (uint256 i; i < v.length; ++i) {
            vm.prank(v[i]);
            net.revealVote(g, Ruling.Lower, Severity.High, _salt(g, v[i]));
        }
        net.finalizeVote(g);
        pot.settle(g);
        uint256 credit = gate.bondCredit(breaker);
        vm.prank(breaker);
        gate.withdrawBondCredit(credit);
        assertEq(gate.collectSlashedBonds(), 2 * (500e6 - 200e6));
        assertEq(usdg.balanceOf(address(gate)), 0);
    }
}
