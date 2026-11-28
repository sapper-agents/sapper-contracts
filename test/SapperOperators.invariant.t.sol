// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {OperatorsFixture} from "./SapperOperators.t.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {MockUSDG} from "./mocks/Mocks.sol";

/// Drives three operators through random claim outcomes, top-ups and exits on the real gate.
contract OperatorsHandler is Test {
    MockUSDG public usdg;
    SapperOperators public ops;
    SapperSettlementGate public gate;
    SapperCheckerNet public net;
    SapperBountyPot public pot;
    address public keeper;
    address public target;

    address[] public operators;
    address[] public checkers;
    mapping(address => uint256) public agentOf;
    bytes32[] public ids;

    uint256 public staked;
    uint256 public returned;
    uint256 public collected;
    uint256 private _salt;

    constructor(
        MockUSDG usdg_,
        SapperOperators ops_,
        SapperBountyPot pot_,
        address keeper_,
        address target_,
        address[] memory operators_,
        uint256[] memory agents_,
        address[] memory checkers_
    ) {
        checkers = checkers_;
        usdg = usdg_;
        ops = ops_;
        gate = ops_.gate();
        net = ops_.checkerNet();
        pot = pot_;
        keeper = keeper_;
        target = target_;
        for (uint256 i; i < operators_.length; ++i) {
            operators.push(operators_[i]);
            agentOf[operators_[i]] = agents_[i];
            staked += ops_.operatorOf(operators_[i]).stake;
        }
    }

    function count() external view returns (uint256) {
        return ids.length;
    }

    function operatorCount() external view returns (uint256) {
        return operators.length;
    }

    function addStake(uint256 o, uint256 amount) external {
        address op = operators[o % operators.length];
        if (!ops.operatorOf(op).registered) return;
        amount = bound(amount, 1, 500e6);
        usdg.mint(op, amount);
        vm.startPrank(op);
        usdg.approve(address(ops), amount);
        ops.addStake(amount);
        vm.stopPrank();
        staked += amount;
    }

    function claim(uint256 o, uint8 severity) external {
        address op = operators[o % operators.length];
        if (!ops.canClaim(op) || _eligible() < 3) return;
        Severity claimed = Severity(severity % 4);
        bytes32 bundleHash = keccak256(abi.encode("bundle", ++_salt));
        uint256 bond = gate.bondFor(claimed);
        usdg.mint(op, bond);
        vm.startPrank(op);
        usdg.approve(address(gate), bond);
        gate.postBond(ops.findingIdOf(op, bundleHash), claimed);
        bytes32 id = ops.claim(target, uint64(block.chainid), uint64(block.number), bundleHash);
        vm.stopPrank();
        ids.push(id);
        vm.roll(block.number + 1);
        net.draw(id);
    }

    /// Outcomes: 0 settles, 1 fails the replay, 2 splits three ways, 3 expires unrated.
    function resolve(uint256 i, uint8 outcome) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        if (gate.status(id) != SapperSettlementGate.Status.Claimed) return;
        outcome %= 4;
        SapperCheckerNet.Round memory r = net.round(id);
        address[] memory assigned = r.assigned;
        // A commit window that another operator's cooldown ran out ends as a silent round.
        if (block.timestamp > r.commitEnd) {
            vm.warp(block.timestamp + 36 minutes);
            net.finalize(id);
            return;
        }
        bool passed = outcome != 1;
        for (uint256 k; k < assigned.length; ++k) {
            bytes32 commitment = net.commitmentOf(
                id, assigned[k], passed, _result(outcome, k), keccak256(abi.encode(id, assigned[k]))
            );
            vm.prank(assigned[k]);
            net.commit(id, commitment);
        }
        for (uint256 k; k < assigned.length; ++k) {
            vm.prank(assigned[k]);
            net.reveal(id, passed, _result(outcome, k), keccak256(abi.encode(id, assigned[k])));
        }
        net.finalize(id);
        if (outcome == 1 || outcome == 2) return;
        if (outcome == 3) {
            vm.warp(block.timestamp + 7 days + 1);
            pot.reclaimExpired(id);
            return;
        }
        address[] memory workers = new address[](1);
        workers[0] = gate.finding(id).breakerOperator;
        uint16[] memory bps = new uint16[](1);
        bps[0] = 10_000;
        vm.prank(keeper);
        gate.rate(id, Severity.Low, keccak256(abi.encode("cause", id)), workers, bps);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(id);
    }

    function close(uint256 i) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        if (!ops.claimOf(id).open) return;
        SapperSettlementGate.Status s = gate.status(id);
        if (s == SapperSettlementGate.Status.Claimed || s == SapperSettlementGate.Status.Confirmed) return;
        ops.close(id);
    }

    function leave(uint256 o) external {
        address op = operators[o % operators.length];
        SapperOperators.Operator memory rec = ops.operatorOf(op);
        if (!rec.registered || rec.openClaims != 0) return;
        vm.startPrank(op);
        if (rec.unlockAt == 0) ops.requestUnregister();
        vm.warp(block.timestamp + net.cooldown());
        uint256 before = usdg.balanceOf(op);
        ops.unregister();
        returned += usdg.balanceOf(op) - before;
        vm.stopPrank();
    }

    function rejoin(uint256 o, uint256 amount) external {
        address op = operators[o % operators.length];
        if (ops.operatorOf(op).registered) return;
        amount = bound(amount, ops.minStake(), 2_000e6);
        usdg.mint(op, amount);
        vm.startPrank(op);
        usdg.approve(address(ops), amount);
        ops.register(agentOf[op], amount);
        vm.stopPrank();
        staked += amount;
    }

    function collect() external {
        collected += ops.collectSlashed();
    }

    /// Every checker reports its own result when the round is meant to end without a majority.
    function _result(uint8 outcome, uint256 k) private pure returns (bytes32) {
        return outcome == 2 ? bytes32(k + 1) : bytes32("r");
    }

    function _eligible() private view returns (uint256 n) {
        for (uint256 i; i < checkers.length; ++i) {
            if (net.isEligible(checkers[i])) ++n;
        }
    }
}

contract SapperOperatorsInvariantTest is OperatorsFixture {
    OperatorsHandler handler;

    function setUp() public override {
        super.setUp();
        _fund(client, 1_000_000e6);
        address[] memory operators = new address[](3);
        uint256[] memory agents = new uint256[](3);
        (operators[0], agents[0]) = (outsider, outsiderAgent);
        (operators[1], agents[1]) = _operator("second", MIN_STAKE * 3);
        (operators[2], agents[2]) = _operator("third", MIN_STAKE * 10);
        for (uint256 i; i < 5; ++i) {
            checkers.push(_stake(string.concat("extra", vm.toString(i)), CHECKER_STAKE));
        }
        handler = new OperatorsHandler(usdg, ops, pot, keeper, target, operators, agents, checkers);
        targetContract(address(handler));
    }

    function invariant_stakeIsBackedByTokens() public view {
        assertEq(usdg.balanceOf(address(ops)), ops.totalStaked() + ops.slashed());
        assertEq(handler.staked(), ops.totalStaked() + ops.slashed() + handler.returned() + handler.collected());
    }

    function invariant_recordsAddUp() public view {
        uint256 stake;
        uint256 open;
        for (uint256 i; i < handler.operatorCount(); ++i) {
            SapperOperators.Operator memory o = ops.operatorOf(handler.operators(i));
            stake += o.stake;
            open += o.openClaims;
            if (o.unlockAt != 0) assertEq(o.openClaims, 0);
            if (!o.registered) assertEq(o.stake, 0);
            assertLe(o.openClaims, ops.maxOpenClaims());
            assertLe(o.settled + o.slashes, o.claims);
        }
        assertEq(stake, ops.totalStaked());

        uint256 tracked;
        for (uint256 i; i < handler.count(); ++i) {
            if (ops.claimOf(handler.ids(i)).open) ++tracked;
        }
        assertEq(open, tracked);
        assertEq(ops.operatorCount(), handler.operatorCount());
    }
}
