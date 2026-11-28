// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";

/// Every claim, draw and dispute walks the whole Checker pool, so each entry has to stand for the
/// minimum stake: tokens below it can neither join the pool nor stay in it after a withdrawal.
contract SapperCheckerNetPoolTest is Fixture {
    function _tryDust(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            address a = address(uint160(0x100000 + i));
            usdg.mint(a, 1);
            vm.startPrank(a);
            usdg.approve(address(net), 1);
            vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.BelowMinStake.selector, 1, MIN_STAKE));
            net.stake(1);
            vm.stopPrank();
        }
    }

    /// One minimum's worth of tokens walked through `n` accounts: stake, unstake all but one unit,
    /// withdraw after the cooldown and pass the tokens on.
    function _recycle(uint256 n) internal {
        address next = address(uint160(0x200000));
        usdg.mint(next, MIN_STAKE);
        for (uint256 i; i < n; ++i) {
            address a = next;
            vm.startPrank(a);
            usdg.approve(address(net), MIN_STAKE);
            net.stake(MIN_STAKE);
            net.requestUnstake(MIN_STAKE - 1);
            vm.warp(block.timestamp + net.cooldown());
            net.withdrawStake();
            next = address(uint160(0x200001 + i));
            usdg.transfer(next, MIN_STAKE - 1);
            vm.stopPrank();
            usdg.mint(next, 1);
        }
    }

    function _cool() internal {
        vm.cool(address(gate));
        vm.cool(address(net));
        vm.cool(address(pot));
        vm.cool(address(scope));
        vm.cool(address(usdg));
    }

    function _claimGas(bytes32 id) internal returns (uint256 used) {
        _postBond(id, Severity.Critical);
        _cool();
        vm.prank(keeper);
        uint256 g = gasleft();
        gate.claim(id, target, chain, uint64(block.number), keccak256(abi.encode("bundle", id)), breaker, agentId, 0);
        used = g - gasleft();
    }

    function _drawGas(bytes32 id) internal returns (uint256 used) {
        vm.roll(block.number + 1);
        _cool();
        uint256 g = gasleft();
        net.draw(id);
        used = g - gasleft();
    }

    function test_aStakeBelowTheMinimumCannotJoinThePool() public {
        address a = makeAddr("newcomer");
        usdg.mint(a, MIN_STAKE + 1);
        vm.startPrank(a);
        usdg.approve(address(net), MIN_STAKE + 1);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.BelowMinStake.selector, 1, MIN_STAKE));
        net.stake(1);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.BelowMinStake.selector, MIN_STAKE - 1, MIN_STAKE));
        net.stake(MIN_STAKE - 1);

        net.stake(MIN_STAKE);
        assertEq(net.poolSize(), 4);
        assertTrue(net.isEligible(a));
        // A member tops up by any amount.
        net.stake(1);
        vm.stopPrank();
        assertEq(net.checkerOf(a).stake, MIN_STAKE + 1);
        assertEq(net.poolSize(), 4);
    }

    function test_recyclingOneMinimumThroughManyAccountsLeavesNoEntryBehind() public {
        uint256 before = net.poolSize();
        _recycle(20);
        assertEq(net.poolSize(), before);
        for (uint256 i; i < 20; ++i) {
            address a = address(uint160(0x200000 + i));
            assertEq(net.checkerOf(a).stake, 1);
            assertFalse(net.isEligible(a));
            assertEq(net.weightOf(a), 0);
        }

        // An evicted account rejoins only with the minimum, and its remainder still comes out in full.
        address first = address(uint160(0x200000));
        usdg.mint(first, MIN_STAKE);
        vm.startPrank(first);
        usdg.approve(address(net), MIN_STAKE);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.BelowMinStake.selector, MIN_STAKE - 1, MIN_STAKE));
        net.stake(MIN_STAKE - 2);
        net.requestUnstake(1);
        vm.warp(block.timestamp + net.cooldown());
        net.withdrawStake();
        vm.stopPrank();
        assertEq(net.checkerOf(first).stake, 0);
        assertEq(usdg.balanceOf(first), MIN_STAKE + 1);
    }

    function test_aPartialWithdrawalThatKeepsTheMinimumStaysInThePool() public {
        address c = checkers[0];
        vm.startPrank(c);
        net.requestUnstake(CHECKER_STAKE - MIN_STAKE);
        vm.warp(block.timestamp + net.cooldown());
        net.withdrawStake();
        vm.stopPrank();
        assertEq(net.checkerOf(c).stake, MIN_STAKE);
        assertTrue(net.isEligible(c));
        assertEq(net.poolSize(), 3);
    }

    /// A Checker slashed below the minimum is out of every draw but still withdraws all it has.
    function test_aCheckerSlashedBelowTheMinimumStillExitsInFull() public {
        address thin = checkers[2];
        vm.startPrank(thin);
        net.requestUnstake(CHECKER_STAKE - MIN_STAKE);
        vm.warp(block.timestamp + net.cooldown());
        net.withdrawStake();
        vm.stopPrank();

        _fund(client, 10_000e6);
        bytes32 id = keccak256("silent");
        _claim(id);
        for (uint256 i; i < 2; ++i) {
            _commit(id, checkers[i], true, RESULT);
        }
        vm.warp(block.timestamp + net.commitWindow() + 1);
        for (uint256 i; i < 2; ++i) {
            _reveal(id, checkers[i], true, RESULT);
        }
        vm.warp(block.timestamp + net.revealWindow());
        net.finalize(id);

        uint256 left = MIN_STAKE * 9 / 10;
        assertEq(net.checkerOf(thin).stake, left);
        assertFalse(net.isEligible(thin));

        uint256 held = usdg.balanceOf(thin);
        vm.startPrank(thin);
        net.requestUnstake(left);
        vm.warp(block.timestamp + net.cooldown());
        net.withdrawStake();
        vm.stopPrank();
        assertEq(net.checkerOf(thin).stake, 0);
        assertEq(usdg.balanceOf(thin), held + left);
        assertEq(net.poolSize(), 2);
    }

    function test_aFullExitLeavesThePool() public {
        address c = checkers[1];
        vm.startPrank(c);
        net.requestUnstake(CHECKER_STAKE);
        vm.warp(block.timestamp + net.cooldown());
        net.withdrawStake();
        vm.stopPrank();
        assertEq(usdg.balanceOf(c), CHECKER_STAKE);
        assertEq(net.poolSize(), 2);
        assertFalse(net.isEligible(c));
    }

    function test_claimAndDrawGasDoNotGrowWithDustOrRecycledStake() public {
        _fund(client, 100_000e6);
        uint256 c0 = _claimGas(keccak256("a"));
        uint256 d0 = _drawGas(keccak256("a"));

        _tryDust(1_000);
        _recycle(50);
        assertEq(net.poolSize(), 3);

        uint256 c1 = _claimGas(keccak256("b"));
        uint256 d1 = _drawGas(keccak256("b"));
        assertLe(c1, c0 + 5_000);
        assertLe(d1, d0 + 5_000);
    }

    function test_disputeGasDoesNotGrowWithDust() public {
        for (uint256 i; i < 5; ++i) {
            checkers.push(_stake(string.concat("voter", vm.toString(i)), CHECKER_STAKE));
        }
        _fund(client, 10_000e6);
        bytes32 id = keccak256("f");
        _confirm(id);
        _rate(id, Severity.Critical, ROOT_CAUSE);
        _tryDust(3_000);
        _cool();
        vm.prank(client);
        uint256 g = gasleft();
        gate.dispute(id, Severity.Low, 0, EVIDENCE);
        assertLt(g - gasleft(), 500_000);
        assertEq(net.poolSize(), 8);
    }

    /// Whatever stakes and withdrawals run, every pool entry holds at least the minimum, so the
    /// pool can never hold more entries than the staked tokens divided by the minimum.
    function testFuzz_everyPoolEntryHoldsTheMinimum(uint256[8] memory staked, uint256[8] memory unstaked) public {
        uint256 eligible = checkers.length;
        for (uint256 i; i < 8; ++i) {
            address a = address(uint160(0x300000 + i));
            uint256 amount = bound(staked[i], 1, 5 * MIN_STAKE);
            usdg.mint(a, amount);
            vm.startPrank(a);
            usdg.approve(address(net), amount);
            if (amount < MIN_STAKE) {
                vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.BelowMinStake.selector, amount, MIN_STAKE));
                net.stake(amount);
                vm.stopPrank();
                continue;
            }
            net.stake(amount);
            uint256 out = bound(unstaked[i], 0, amount);
            if (out != 0) {
                net.requestUnstake(out);
                vm.warp(block.timestamp + net.cooldown());
                net.withdrawStake();
            }
            vm.stopPrank();
            assertEq(net.isEligible(a), amount - out >= MIN_STAKE);
            if (net.isEligible(a)) ++eligible;
        }
        // Nothing below the minimum is left in the pool: every entry can be drawn.
        assertEq(net.poolSize(), eligible);
        assertLe(net.poolSize() * MIN_STAKE, usdg.balanceOf(address(net)));
    }
}
