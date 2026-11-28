// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {MockRewardSapr, MockFindings, MockControl} from "./mocks/BoostMocks.sol";

/// SapperBoost against findings whose status the test sets, for the paths a real gate rarely takes.
contract SapperBoostFuzzTest is Test {
    MockRewardSapr sapr;
    MockFindings findings;
    SapperBoost boost;

    address constant TARGET = address(0x7A26E7);
    uint64 constant CHAIN = 99901;
    uint256 constant NOTICE = 7 days;
    uint256 constant EXIT = 3 days;
    uint256 constant MAX_OPEN = 120 days;
    uint256 constant SUPPLY = 1_000_000_000e18;
    uint8 constant CLAIMED = 1;
    uint8 constant SETTLED = 5;

    uint256 nextFinding;

    function setUp() public {
        vm.warp(1_795_000_000);
        sapr = new MockRewardSapr();
        findings = new MockFindings();
        boost = new SapperBoost(address(sapr), address(findings), NOTICE, EXIT, MAX_OPEN);
    }

    function _actor(uint256 i) internal pure returns (address) {
        return address(uint160(0xB0057 + i));
    }

    function _boost(address who, uint256 amount) internal {
        sapr.mint(who, amount);
        vm.startPrank(who);
        sapr.approve(address(boost), amount);
        boost.boost(TARGET, CHAIN, amount);
        vm.stopPrank();
    }

    function _open() internal returns (bytes32 id) {
        id = bytes32(++nextFinding);
        findings.open(id, TARGET, CHAIN);
        boost.checkpoint(id);
    }

    function _payees(bytes32 id, uint16[3] memory weights, uint256 nWorkers, uint256 nCheckers)
        internal
        returns (address[] memory workers, address[] memory checkers)
    {
        workers = new address[](nWorkers);
        uint16[] memory bps = new uint16[](nWorkers);
        uint256 left = 10_000;
        for (uint256 i; i < nWorkers; ++i) {
            workers[i] = address(uint160(0x3011 + i));
            bps[i] = i == nWorkers - 1 ? uint16(left) : uint16(bound(weights[i], 0, left));
            left -= bps[i];
        }
        checkers = new address[](nCheckers);
        for (uint256 i; i < nCheckers; ++i) {
            checkers[i] = address(uint160(0xC4EC + i));
        }
        findings.setPayees(id, workers, bps, checkers);
    }

    function _worth(address who) internal view returns (uint256 assets) {
        (assets,,,) = boost.positionOf(who, TARGET, CHAIN);
    }

    function _exit(address who) internal returns (uint256 amount) {
        vm.startPrank(who);
        boost.requestUnboost(TARGET, CHAIN);
        vm.warp(block.timestamp + NOTICE);
        amount = boost.withdraw(TARGET, CHAIN);
        vm.stopPrank();
    }

    function _fraction(uint8 severity) internal pure returns (uint256) {
        return severity == 3 ? 10_000 : severity == 2 ? 2_500 : severity == 1 ? 500 : 0;
    }

    function testFuzz_payoutSplitIsExact(
        uint256[3] memory amounts,
        uint8 severity,
        uint16[3] memory weights,
        uint8 nWorkers,
        uint8 nCheckers
    ) public {
        severity = severity % 4;
        uint256 total;
        for (uint256 i; i < 3; ++i) {
            amounts[i] = bound(amounts[i], 1, SUPPLY / 3);
            total += amounts[i];
            _boost(_actor(i), amounts[i]);
        }
        bytes32 id = _open();
        (address[] memory workers, address[] memory checkers) =
            _payees(id, weights, bound(nWorkers, 1, 3), bound(nCheckers, 0, 5));
        findings.set(id, SETTLED, severity);

        uint256 expected = total * _fraction(severity) / 10_000;
        assertEq(boost.pay(id), expected);
        assertEq(_credited(workers, checkers, expected), expected, "credits sum to the payout");
        assertEq(boost.totalBoosted(), total - expected);
        assertEq(sapr.balanceOf(address(boost)), total);
        for (uint256 i; i < 3; ++i) {
            assertEq(_worth(_actor(i)), amounts[i] * (total - expected) / total, "pro rata");
        }

        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotOpen.selector, id));
        boost.pay(id);
    }

    function _credited(address[] memory workers, address[] memory checkers, uint256 paid)
        internal
        view
        returns (uint256 credited)
    {
        uint256 each = checkers.length == 0 ? 0 : paid * 1_000 / (10_000 * checkers.length);
        for (uint256 i; i < checkers.length; ++i) {
            assertEq(boost.owed(checkers[i]), each);
            credited += each;
        }
        for (uint256 i; i < workers.length; ++i) {
            credited += boost.owed(workers[i]);
        }
    }

    SapperBoost local;
    MockControl control;

    function _boostHere(uint256 i, uint256 amount) internal {
        sapr.mint(_actor(i), amount);
        vm.startPrank(_actor(i));
        sapr.approve(address(local), amount);
        local.boost(TARGET, uint64(block.chainid), amount);
        vm.stopPrank();
    }

    /// Marks payees as conflicted by bit: bit 0 names the first worker as the client, the other
    /// bits make a worker or checker a controller of the contract.
    function _conflict(bytes32 id, address[] memory workers, address[] memory checkers, uint8 mask) internal {
        if (mask & 1 != 0) findings.setClient(id, workers[0]);
        for (uint256 i = 1; i < workers.length; ++i) {
            control.set(TARGET, workers[i], mask >> i & 1 != 0);
        }
        for (uint256 i; i < checkers.length; ++i) {
            control.set(TARGET, checkers[i], mask >> (3 + i) & 1 != 0);
        }
    }

    function _creditedHere(address[] memory workers, address[] memory checkers, uint8 mask, uint256 due)
        internal
        view
        returns (uint256 credited)
    {
        for (uint256 i; i < workers.length; ++i) {
            if (mask >> i & 1 != 0) assertEq(local.owed(workers[i]), 0);
            credited += local.owed(workers[i]);
        }
        for (uint256 i; i < checkers.length; ++i) {
            if (mask >> (3 + i) & 1 != 0) assertEq(local.owed(checkers[i]), 0);
            else assertEq(local.owed(checkers[i]), due * 1_000 / (10_000 * checkers.length));
            credited += local.owed(checkers[i]);
        }
    }

    /// Any mix of conflicted payees: their shares are not taken, the rest are paid in full, and
    /// what stays is still shared pro rata.
    function testFuzz_withheldSharesStayWithTheBoosters(
        uint256[3] memory amounts,
        uint8 severity,
        uint16[3] memory weights,
        uint8 nCheckers,
        uint8 mask
    ) public {
        control = new MockControl();
        findings.setScope(address(control));
        local = new SapperBoost(address(sapr), address(findings), NOTICE, EXIT, MAX_OPEN);
        uint256 total;
        for (uint256 i; i < 3; ++i) {
            amounts[i] = bound(amounts[i], 1, SUPPLY / 3);
            total += amounts[i];
            _boostHere(i, amounts[i]);
        }
        bytes32 id = bytes32(++nextFinding);
        findings.open(id, TARGET, uint64(block.chainid));
        local.checkpoint(id);
        (address[] memory workers, address[] memory checkers) = _payees(id, weights, 3, bound(nCheckers, 0, 5));
        _conflict(id, workers, checkers, mask);
        findings.set(id, SETTLED, severity % 4);

        uint256 due = total * _fraction(severity % 4) / 10_000;
        uint256 paid = local.pay(id);
        assertLe(paid, due);
        assertEq(_creditedHere(workers, checkers, mask, due), paid, "what left the pool is what was credited");
        if (mask == 0) assertEq(paid, due);
        assertEq(local.totalBoosted(), total - paid);
        assertEq(sapr.balanceOf(address(local)), total);
        _proRataHere(amounts, total, total - paid);
    }

    function _proRataHere(uint256[3] memory amounts, uint256 total, uint256 left) internal view {
        for (uint256 i; i < 3; ++i) {
            (uint256 worth,,,) = local.positionOf(_actor(i), TARGET, uint64(block.chainid));
            assertEq(worth, amounts[i] * left / total, "pro rata");
        }
    }

    /// Who controls a contract on another chain cannot be read here, so only its client is held back.
    function test_onAnotherChainOnlyTheClientIsHeldBack() public {
        MockControl remoteControl = new MockControl();
        findings.setScope(address(remoteControl));
        SapperBoost remote = new SapperBoost(address(sapr), address(findings), NOTICE, EXIT, MAX_OPEN);
        sapr.mint(_actor(0), 900e18);
        vm.startPrank(_actor(0));
        sapr.approve(address(remote), 900e18);
        remote.boost(TARGET, CHAIN, 900e18);
        vm.stopPrank();
        bytes32 id = bytes32(++nextFinding);
        findings.open(id, TARGET, CHAIN);
        remote.checkpoint(id);
        uint16[3] memory weights = [uint16(4_000), 6_000, 0];
        (address[] memory workers,) = _payees(id, weights, 2, 0);
        remoteControl.set(TARGET, workers[0], true);
        findings.setClient(id, workers[1]);
        findings.set(id, SETTLED, 3);

        assertEq(remote.pay(id), 360e18);
        assertEq(remote.owed(workers[0]), 360e18);
        assertEq(remote.owed(workers[1]), 0);
        assertEq(remote.boostOf(TARGET, CHAIN), 540e18);
    }

    function testFuzz_lateBoostNeverPays(uint256 early, uint256 late, uint8 severity) public {
        severity = severity % 4;
        early = bound(early, 1, SUPPLY / 2);
        late = bound(late, 1, SUPPLY / 2);
        _boost(_actor(0), early);
        bytes32 id = _open();
        _boost(_actor(1), late);
        assertEq(boost.atStake(id), early);

        uint16[3] memory weights;
        _payees(id, weights, 1, 3);
        findings.set(id, SETTLED, severity);
        uint256 paid = boost.pay(id);
        assertEq(paid, early * _fraction(severity) / 10_000);
        assertEq(_worth(_actor(1)), late);
        assertEq(_exit(_actor(1)), late);
        assertEq(_exit(_actor(0)), early - paid);
        assertEq(sapr.balanceOf(address(boost)), paid);
    }

    function testFuzz_everyTokenIsWithdrawnOrOwed(uint256[4] memory amounts, uint8[3] memory severities) public {
        uint256 deposited;
        uint256 paid;
        uint16[3] memory weights = [uint16(5_000), 3_000, 0];
        for (uint256 round; round < 3; ++round) {
            for (uint256 i; i < 4; ++i) {
                uint256 amount = bound(amounts[i], 1, SUPPLY / 12) + round;
                deposited += amount;
                _boost(_actor(i), amount);
            }
            bytes32 id = _open();
            _payees(id, weights, 3, 3);
            findings.set(id, SETTLED, severities[round] % 4);
            paid += boost.pay(id);
        }

        uint256 withdrawn;
        for (uint256 i; i < 4; ++i) {
            withdrawn += _exit(_actor(i));
        }
        assertEq(withdrawn + paid, deposited);
        assertEq(boost.totalBoosted(), 0);
        assertEq(sapr.balanceOf(address(boost)), paid);
    }

    function testFuzz_holderRewardsNeverExceedWhatArrived(
        uint256[3] memory amounts,
        uint256[3] memory rewards,
        uint8 severity
    ) public {
        uint256 arrived;
        for (uint256 i; i < 3; ++i) {
            _boost(_actor(i), bound(amounts[i], 1, SUPPLY / 3));
            uint256 reward = rewards[i] % 4 == 0 ? 0 : bound(rewards[i], 1e12, 1_000 ether);
            vm.deal(address(this), reward);
            sapr.accrue{value: reward}(address(boost));
            arrived += reward;
            boost.claimTokenRewards();
            if (i == 1) {
                bytes32 id = _open();
                uint16[3] memory weights;
                _payees(id, weights, 1, 3);
                findings.set(id, SETTLED, severity % 3);
                boost.pay(id);
            }
        }

        uint256 collected;
        for (uint256 i; i < 3; ++i) {
            address who = _actor(i);
            uint256 pending = boost.pendingRewards(who, TARGET, CHAIN);
            if (pending == 0) continue;
            vm.prank(who);
            assertEq(boost.collectRewards(TARGET, CHAIN), pending);
            collected += pending;
        }
        assertLe(collected, arrived);
        assertEq(address(boost).balance, arrived - collected);
        assertGe(address(boost).balance, boost.rewardsReserved());
        // Rounding leaves less than a gwei behind per claim and round at full supply.
        assertLe(arrived - collected, 1e11);
    }

    function test_staleCheckpointReleasesWhenTheGateStopsAnswering() public {
        _boost(_actor(0), 500e18);
        bytes32 id = _open();
        findings.setDown(true);

        vm.expectRevert(abi.encodeWithSelector(SapperBoost.FindingStillOpen.selector, id));
        boost.release(id);
        vm.warp(block.timestamp + MAX_OPEN + 1);
        boost.release(id);
        assertEq(_exit(_actor(0)), 500e18);
    }

    function test_staleCheckpointReleasesWhenTheGateNeverClosesIt() public {
        _boost(_actor(0), 500e18);
        bytes32 id = _open();
        vm.warp(block.timestamp + MAX_OPEN);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.FindingStillOpen.selector, id));
        boost.release(id);
        vm.warp(block.timestamp + 1);
        boost.release(id);
        (, uint256 held,,) = boost.positionOf(_actor(0), TARGET, CHAIN);
        assertEq(held, 0);
    }

    function test_settledFindingIsPaidNotReleasedHoweverOld() public {
        _boost(_actor(0), 500e18);
        bytes32 id = _open();
        uint16[3] memory weights;
        _payees(id, weights, 1, 3);
        findings.set(id, SETTLED, 3);
        vm.warp(block.timestamp + MAX_OPEN + 1);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.FindingStillOpen.selector, id));
        boost.release(id);
        assertEq(boost.pay(id), 500e18);
    }

    /// A settled finding whose payees cannot be read can be neither paid nor, at first, released.
    function test_anyCheckpointReleasesAfterTwiceMaxOpen() public {
        _boost(_actor(0), 500e18);
        bytes32 id = _open();
        findings.set(id, SETTLED, 3);
        findings.setPayeesDown(true);

        vm.warp(block.timestamp + MAX_OPEN + 1);
        vm.expectRevert("gate down");
        boost.pay(id);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.FindingStillOpen.selector, id));
        boost.release(id);

        vm.warp(block.timestamp + MAX_OPEN);
        findings.setDown(true);
        boost.release(id);
        assertEq(_exit(_actor(0)), 500e18);
    }

    /// Rounds a Critical emptied are skipped by later payouts and stay out of what is at stake.
    function test_emptiedRoundsAreSkipped() public {
        uint16[3] memory weights;
        for (uint256 i; i < 4; ++i) {
            _boost(_actor(i), 100e18);
            bytes32 id = _open();
            _payees(id, weights, 1, 3);
            findings.set(id, SETTLED, 3);
            assertEq(boost.pay(id), 100e18);
        }
        _boost(_actor(0), 40e18);
        bytes32 last = _open();
        assertEq(boost.atStake(last), 40e18);
        _payees(last, weights, 1, 3);
        findings.set(last, SETTLED, 2);
        assertEq(boost.pay(last), 10e18);
        (uint256 assets, uint256 rounds,) = boost.poolOf(TARGET, CHAIN);
        assertEq(assets, 30e18);
        assertEq(rounds, 6);
        assertEq(_exit(_actor(0)), 30e18);
    }

    function test_findingWithoutWorkersPaysNothing() public {
        _boost(_actor(0), 500e18);
        bytes32 id = _open();
        findings.set(id, SETTLED, 3);
        assertEq(boost.pay(id), 0);
        assertEq(_exit(_actor(0)), 500e18);
    }

    function test_checkpointOnAnEmptyPoolHoldsNothing() public {
        bytes32 id = _open();
        _boost(_actor(0), 500e18);
        assertEq(boost.atStake(id), 0);
        (,, uint256 heldUpTo) = boost.poolOf(TARGET, CHAIN);
        assertEq(heldUpTo, 0);
        uint16[3] memory weights;
        _payees(id, weights, 1, 3);
        findings.set(id, SETTLED, 3);
        assertEq(boost.pay(id), 0);
        assertEq(_exit(_actor(0)), 500e18);
    }

    function test_emptiedRoundIsReusedAfterACheckpoint() public {
        _boost(_actor(0), 500e18);
        _exit(_actor(0));
        bytes32 id = _open();
        (, uint256 rounds,) = boost.poolOf(TARGET, CHAIN);
        assertEq(rounds, 1);
        _boost(_actor(1), 200e18);
        assertEq(boost.atStake(id), 0);
    }
}
