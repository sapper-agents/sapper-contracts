// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SapperFixBond} from "../src/SapperFixBond.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {MockSapr, StubGate} from "./mocks/FixBondMocks.sol";

contract SapperFixBondFuzzTest is Test {
    MockSapr sapr;
    StubGate gate;
    SapperFixBond bond;

    address owner = makeAddr("owner");
    address verifier = makeAddr("verifier");
    address treasury = makeAddr("treasury");
    address client = makeAddr("client");

    uint32[3] presets = [uint32(24 hours), 72 hours, 7 days];
    uint64 constant START = 1_800_000_000;

    function setUp() public {
        vm.warp(START);
        sapr = new MockSapr();
        gate = new StubGate();
        bond = new SapperFixBond(address(sapr), address(gate), verifier, treasury, owner);
    }

    function _bond(uint256 amount, uint32 deadline) internal {
        sapr.mint(client, amount);
        vm.startPrank(client);
        sapr.approve(address(bond), amount);
        bond.bond(amount, deadline);
        vm.stopPrank();
    }

    function _settle(bytes32 id, Severity severity) internal {
        gate.set(id, client, SapperSettlementGate.Status.Settled, severity, 0, keccak256(abi.encode(id)));
    }

    function testFuzz_forfeitShape(uint64 elapsed, uint64 deadline) public view {
        deadline = uint64(bound(deadline, 1, 365 days));
        uint256 bps = bond.forfeitBps(elapsed, deadline);
        assertEq(bps == 0, elapsed <= deadline);
        assertLe(bps, 5_000);
        assertEq(bps % 1_000, 0);
        if (elapsed > deadline && elapsed < 5 * uint256(deadline)) assertEq(bps, (elapsed / deadline) * 1_000);
        if (elapsed >= 5 * uint256(deadline)) assertEq(bps, 5_000);
        if (elapsed < type(uint64).max) assertGe(bond.forfeitBps(uint256(elapsed) + 1, deadline), bps);
    }

    function testFuzz_recordFixPaysExactlyTheRule(uint128 amount, uint8 preset, uint8 sev, uint64 elapsed) public {
        amount = uint128(bound(amount, 1, 1e27));
        uint32 critical = presets[preset % 3];
        Severity severity = Severity(bound(sev, 1, 3));
        uint64 deadline = bond.deadlineFor(critical, severity);
        elapsed = uint64(bound(elapsed, 0, 20 * uint256(deadline)));
        _bond(amount, critical);
        bytes32 id = keccak256("fuzzed");
        _settle(id, severity);

        vm.warp(START + elapsed);
        vm.prank(verifier);
        bond.recordFix(id, START, START + elapsed);

        uint256 steps = elapsed <= deadline ? 0 : elapsed / deadline;
        uint256 bps = steps > 5 ? 5_000 : steps * 1_000;
        uint256 forfeited = uint256(amount) * bps / 10_000;
        assertEq(sapr.balanceOf(treasury), forfeited);
        assertEq(bond.bondOf(client).amount, amount - forfeited);
        assertEq(sapr.balanceOf(address(bond)), amount - forfeited);
        assertEq(bond.totalBonded(), amount - forfeited);
        assertLe(forfeited, uint256(amount) / 2);
        (uint32 kept, uint32 missed) = bond.recordOf(client);
        assertEq(kept, bps == 0 ? 1 : 0);
        assertEq(missed, bps == 0 ? 0 : 1);
    }

    /// However late and however often anyone else calls in, an open finding costs nothing until
    /// the verifier records its fix.
    function testFuzz_noForfeitWhileUnresolved(uint128 amount, uint64 wait, address caller, uint64 claimedFix) public {
        vm.assume(caller != verifier && caller != address(0));
        amount = uint128(bound(amount, 1, 1e27));
        wait = uint64(bound(wait, 0, 1_000 days));
        _bond(amount, 24 hours);
        bytes32 id = keccak256("open");
        _settle(id, Severity.Critical);
        vm.warp(START + wait);

        vm.startPrank(caller);
        vm.expectRevert(SapperFixBond.NotVerifier.selector);
        bond.recordFix(id, START, claimedFix);
        vm.expectRevert(SapperFixBond.NotVerifier.selector);
        bond.settleExit(client, new bytes32[](0), new uint64[](0));
        vm.expectRevert();
        bond.withdraw();
        vm.stopPrank();

        assertEq(bond.bondOf(client).amount, amount);
        assertEq(sapr.balanceOf(treasury), 0);
        assertEq(uint8(bond.outcomeOf(id)), uint8(SapperFixBond.Outcome.None));
    }

    /// The exit date depends on nothing but when it was asked for.
    function testFuzz_exitTiming(uint128 amount, uint8 preset, uint64 before, uint64 probe, bool open) public {
        amount = uint128(bound(amount, 1, 1e27));
        before = uint64(bound(before, 0, 400 days));
        _bond(amount, presets[preset % 3]);
        bytes32 id = keccak256("maybe open");
        if (open) _settle(id, Severity.Critical);

        vm.warp(START + before);
        vm.prank(client);
        bond.requestExit();
        uint64 at = START + before + 14 days;
        assertEq(bond.exitAt(client), at);

        probe = uint64(bound(probe, START + before, at + 30 days));
        vm.warp(probe);
        bytes32[] memory none = new bytes32[](0);
        uint64[] memory noTimes = new uint64[](0);
        if (probe < at) {
            vm.prank(verifier);
            vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoticeRunning.selector, at));
            bond.settleExit(client, none, noTimes);
        }
        if (probe < at + 3 days) {
            vm.prank(client);
            vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoticeRunning.selector, at + 3 days));
            bond.withdraw();
            assertEq(bond.bondOf(client).amount, amount);
            return;
        }
        vm.prank(client);
        bond.withdraw();
        assertEq(sapr.balanceOf(client), amount);
        assertEq(sapr.balanceOf(treasury), 0);
    }

    function testFuzz_exitChargeIsTheRuleMeasuredAtExit(
        uint128 amount,
        uint8 preset,
        uint8 sev,
        uint64 age,
        uint64 late
    ) public {
        amount = uint128(bound(amount, 1, 1e27));
        uint32 critical = presets[preset % 3];
        Severity severity = Severity(bound(sev, 1, 3));
        age = uint64(bound(age, 1, 200 days));
        late = uint64(bound(late, 0, 60 days));
        _bond(amount, critical);
        bytes32 id = keccak256("left open");
        _settle(id, severity);

        vm.warp(START + age);
        vm.prank(client);
        bond.requestExit();
        vm.warp(START + age + 14 days + late);

        bytes32[] memory open = new bytes32[](1);
        uint64[] memory times = new uint64[](1);
        open[0] = id;
        times[0] = START;
        vm.prank(verifier);
        bond.settleExit(client, open, times);

        uint256 bps = bond.forfeitBps(uint256(age) + 14 days + late, bond.deadlineFor(critical, severity));
        if (bps == 0) bps = 1_000;
        uint256 forfeited = uint256(amount) * bps / 10_000;
        assertEq(sapr.balanceOf(treasury), forfeited);
        assertEq(sapr.balanceOf(client), amount - forfeited);
        assertEq(sapr.balanceOf(address(bond)), 0);
        assertEq(bond.totalBonded(), 0);
    }

    function testFuzz_verifierIsBoundToTheGate(uint8 status, bool rated, uint64 reviewEndsAt, uint64 fixedAfter)
        public
    {
        _bond(1e24, 24 hours);
        bytes32 id = keccak256("status");
        SapperSettlementGate.Status s = SapperSettlementGate.Status(bound(status, 0, 7));
        fixedAfter = uint64(bound(fixedAfter, 0, 30 days));
        reviewEndsAt = uint64(bound(reviewEndsAt, START, START + 60 days));
        gate.set(id, client, s, Severity.Critical, reviewEndsAt, rated ? keccak256("cause") : bytes32(0));
        vm.warp(START + 30 days);

        bool closed = s == SapperSettlementGate.Status.Settled || s == SapperSettlementGate.Status.Expired
            || (s == SapperSettlementGate.Status.Review && block.timestamp >= reviewEndsAt);
        vm.prank(verifier);
        if (!rated || !closed) {
            vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotOnRecord.selector, id));
            bond.recordFix(id, START, START + fixedAfter);
            assertEq(sapr.balanceOf(treasury), 0);
            return;
        }
        bond.recordFix(id, START, START + fixedAfter);
        assertTrue(bond.outcomeOf(id) != SapperFixBond.Outcome.None);
    }
}
