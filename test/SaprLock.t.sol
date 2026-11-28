// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {VestingWalletCliff} from "@openzeppelin/contracts/finance/VestingWalletCliff.sol";
import {SaprLock} from "../src/SaprLock.sol";
import {MockRewardToken} from "./mocks/MockRewardToken.sol";
import {MockUSDG} from "./mocks/Mocks.sol";

contract SaprLockTest is Test {
    uint64 constant CLIFF = 90 days;
    uint64 constant DURATION = 365 days;
    uint256 constant TOTAL = 50_000_000e18;

    MockRewardToken sapr;
    SaprLock lock;
    address team = makeAddr("team");
    uint256 t0;

    function setUp() public {
        vm.warp(1_800_000_000);
        t0 = block.timestamp;
        sapr = new MockRewardToken();
        lock = new SaprLock(IERC20(address(sapr)), team, 0, CLIFF, DURATION);
        sapr.mint(address(lock), TOTAL);
    }

    function test_schedule() public view {
        assertEq(lock.start(), t0);
        assertEq(lock.cliff(), t0 + CLIFF);
        assertEq(lock.duration(), DURATION);
        assertEq(lock.end(), t0 + DURATION);
        assertEq(lock.owner(), team);
        assertEq(address(lock.token()), address(sapr));
    }

    function test_givenStart() public {
        SaprLock later = new SaprLock(IERC20(address(sapr)), team, uint64(t0 + 7 days), CLIFF, DURATION);
        assertEq(later.start(), t0 + 7 days);
        assertEq(later.cliff(), t0 + 7 days + CLIFF);
    }

    function test_constructorRefusals() public {
        vm.expectRevert(SaprLock.ZeroToken.selector);
        new SaprLock(IERC20(address(0)), team, 0, CLIFF, DURATION);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new SaprLock(IERC20(address(sapr)), address(0), 0, CLIFF, DURATION);
        vm.expectRevert(
            abi.encodeWithSelector(VestingWalletCliff.InvalidCliffDuration.selector, DURATION + 1, DURATION)
        );
        new SaprLock(IERC20(address(sapr)), team, 0, DURATION + 1, DURATION);
    }

    function test_nothingBeforeTheCliff() public {
        vm.warp(t0 + CLIFF - 1);
        assertEq(lock.releasable(address(sapr)), 0);
        lock.release(address(sapr));
        assertEq(sapr.balanceOf(team), 0);
        assertEq(sapr.balanceOf(address(lock)), TOTAL);
    }

    function test_cliffReleasesTheStraightLineShare() public {
        vm.warp(t0 + CLIFF);
        uint256 due = TOTAL * CLIFF / DURATION;
        assertEq(lock.releasable(address(sapr)), due);
        vm.prank(makeAddr("anyone"));
        lock.release(address(sapr));
        assertEq(sapr.balanceOf(team), due);
        assertEq(lock.released(address(sapr)), due);
    }

    function test_everythingAtTheEnd() public {
        vm.warp(t0 + CLIFF);
        lock.release(address(sapr));
        vm.warp(t0 + DURATION);
        lock.release(address(sapr));
        assertEq(sapr.balanceOf(team), TOTAL);
        assertEq(sapr.balanceOf(address(lock)), 0);
    }

    /// The beneficiary has no way to take tokens early: its only levers are releasing what has vested and naming
    /// a new beneficiary, which leaves the schedule as it was.
    function test_noEarlyExit() public {
        vm.warp(t0 + 30 days);
        vm.startPrank(team);
        lock.release(address(sapr));
        address next = makeAddr("next");
        lock.transferOwnership(next);
        vm.stopPrank();
        assertEq(sapr.balanceOf(team), 0);
        assertEq(lock.cliff(), t0 + CLIFF);
        assertEq(lock.end(), t0 + DURATION);

        vm.warp(t0 + CLIFF);
        lock.release(address(sapr));
        assertEq(sapr.balanceOf(next), TOTAL * CLIFF / DURATION);
        assertEq(sapr.balanceOf(team), 0);
    }

    function test_claimRewardsPaysTheBeneficiaryAtOnce() public {
        sapr.accrue{value: 3 ether}(address(lock));
        vm.prank(makeAddr("keeper"));
        vm.expectEmit(address(lock));
        emit SaprLock.RewardsClaimed(team, 3 ether);
        assertEq(lock.claimRewards(), 3 ether);
        assertEq(team.balance, 3 ether);
        assertEq(address(lock).balance, 0);
        assertEq(lock.claimRewards(), 0);
    }

    function test_claimRewardsFollowsTheBeneficiary() public {
        address next = makeAddr("next");
        vm.prank(team);
        lock.transferOwnership(next);
        sapr.accrue{value: 1 ether}(address(lock));
        lock.claimRewards();
        assertEq(next.balance, 1 ether);
        assertEq(team.balance, 0);
    }

    function test_claimRewardsAfterRenounceReverts() public {
        vm.prank(team);
        lock.renounceOwnership();
        sapr.accrue{value: 1 ether}(address(lock));
        vm.expectRevert(SaprLock.NoBeneficiary.selector);
        lock.claimRewards();
    }

    function test_claimRewardsOnATokenWithoutRewardsReverts() public {
        MockUSDG plain = new MockUSDG();
        SaprLock other = new SaprLock(IERC20(address(plain)), team, 0, CLIFF, DURATION);
        vm.expectRevert();
        other.claimRewards();
    }

    /// Rewards pushed before the lock had code arrive as native HYPE; they vest on the same schedule.
    function test_nativeVestsOnTheSameSchedule() public {
        vm.deal(address(lock), 2 ether);
        vm.warp(t0 + CLIFF - 1);
        assertEq(lock.releasable(), 0);
        vm.warp(t0 + DURATION / 2);
        lock.release();
        assertEq(team.balance, 1 ether);
    }

    function testFuzz_vestedFollowsTheSchedule(uint128 total, uint64 cliff, uint64 duration, uint64 elapsed) public {
        duration = uint64(bound(duration, 1, 10 * 365 days));
        cliff = uint64(bound(cliff, 0, duration));
        elapsed = uint64(bound(elapsed, 0, 2 * uint256(duration)));
        total = uint128(bound(total, 1, 1e33));
        SaprLock l = new SaprLock(IERC20(address(sapr)), team, 0, cliff, duration);
        sapr.mint(address(l), total);

        uint64 at = uint64(t0) + elapsed;
        uint256 expected = elapsed < cliff ? 0 : elapsed >= duration ? total : uint256(total) * elapsed / duration;
        assertEq(l.vestedAmount(address(sapr), at), expected);
    }

    /// However often and whenever it is released, the beneficiary never gets more than has vested, and gets
    /// everything by the end.
    function testFuzz_releasesNeverRunAhead(uint128 total, uint64[6] memory gaps) public {
        total = uint128(bound(total, 1, 1e33));
        SaprLock l = new SaprLock(IERC20(address(sapr)), team, 0, CLIFF, DURATION);
        sapr.mint(address(l), total);
        uint256 before = sapr.balanceOf(team);
        uint256 last;
        for (uint256 i; i < gaps.length; i++) {
            vm.warp(block.timestamp + bound(gaps[i], 0, 120 days));
            l.release(address(sapr));
            uint256 got = sapr.balanceOf(team) - before;
            assertEq(got, l.vestedAmount(address(sapr), uint64(block.timestamp)));
            assertGe(got, last);
            assertLe(got, total);
            last = got;
        }
        vm.warp(l.end());
        l.release(address(sapr));
        assertEq(sapr.balanceOf(team) - before, total);
        assertEq(sapr.balanceOf(address(l)), 0);
    }

    /// Tokens added after the start count toward the same schedule, as if they had been there from the start.
    function testFuzz_topUpJoinsTheSchedule(uint96 first, uint96 extra, uint64 elapsed) public {
        first = uint96(bound(first, 1, type(uint96).max));
        extra = uint96(bound(extra, 1, type(uint96).max));
        elapsed = uint64(bound(elapsed, CLIFF, DURATION));
        SaprLock l = new SaprLock(IERC20(address(sapr)), team, 0, CLIFF, DURATION);
        sapr.mint(address(l), first);
        vm.warp(t0 + CLIFF);
        l.release(address(sapr));
        sapr.mint(address(l), extra);
        vm.warp(t0 + elapsed);
        uint256 total = uint256(first) + extra;
        assertEq(l.released(address(sapr)) + l.releasable(address(sapr)), total * elapsed / DURATION);
    }
}
