// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";
import {MockSapr, MockRewardSapr, HandoverTarget} from "./mocks/BoostMocks.sol";
import {OwnedTarget, RoleTarget} from "./mocks/Mocks.sol";

/// SapperBoost against the real scope, pot, checker net and gate.
contract SapperBoostTest is Fixture {
    MockRewardSapr sapr;
    SapperBoost boost;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    uint256 constant NOTICE = 7 days;
    uint256 constant EXIT = 3 days;
    uint256 constant MAX_OPEN = 120 days;
    bytes32 constant F1 = keccak256("finding one");
    bytes32 constant F2 = keccak256("finding two");

    event Boosted(
        address indexed target, uint64 indexed chainId, address indexed booster, uint256 amount, uint256 round
    );
    event Checkpointed(bytes32 indexed findingId, address indexed target, uint64 indexed chainId, uint256 atStake);
    event Paid(
        bytes32 indexed findingId, address indexed target, uint64 indexed chainId, uint8 severity, uint256 amount
    );

    function setUp() public override {
        vm.warp(1_795_000_000);
        super.setUp();
        sapr = new MockRewardSapr();
        boost = new SapperBoost(address(sapr), address(gate), NOTICE, EXIT, MAX_OPEN);
        _fund(client, 25_000e6);
        // Room for a notice to run out while a claim waits for its rating.
        vm.prank(owner);
        gate.setRatingWindow(30 days);
    }

    function _boost(address who, uint256 amount) internal {
        _boostOn(who, target, amount);
    }

    function _boostOn(address who, address on, uint256 amount) internal {
        sapr.mint(who, amount);
        vm.startPrank(who);
        sapr.approve(address(boost), amount);
        boost.boost(on, chain, amount);
        vm.stopPrank();
    }

    function _request(address who) internal {
        vm.prank(who);
        boost.requestUnboost(target, chain);
    }

    function _withdraw(address who) internal returns (uint256 amount) {
        vm.prank(who);
        amount = boost.withdraw(target, chain);
    }

    /// Claim, checkpoint while the gate shows Claimed, then a passing replay.
    function _open(bytes32 id) internal {
        _claim(id);
        boost.checkpoint(id);
        _replay(id, true, RESULT);
    }

    function _settle(bytes32 id, Severity severity) internal {
        _rate(id, severity, keccak256(abi.encode("cause", id)));
        vm.warp(block.timestamp + 72 hours);
        pot.settle(id);
    }

    function _worth(address who) internal view returns (uint256 assets) {
        (assets,,,) = boost.positionOf(who, target, chain);
    }

    function _held(address who) internal view returns (uint256 held) {
        (, held,,) = boost.positionOf(who, target, chain);
    }

    function test_constructorChecks() public {
        vm.expectRevert(SapperBoost.NotAContract.selector);
        new SapperBoost(address(0), address(gate), NOTICE, EXIT, MAX_OPEN);
        vm.expectRevert(SapperBoost.NotAContract.selector);
        new SapperBoost(address(sapr), makeAddr("no code"), NOTICE, EXIT, MAX_OPEN);
        vm.expectRevert(SapperBoost.BadConfig.selector);
        new SapperBoost(address(sapr), address(gate), NOTICE, 0, MAX_OPEN);
        vm.expectRevert(SapperBoost.BadConfig.selector);
        new SapperBoost(address(sapr), address(gate), NOTICE, EXIT, 0);
        vm.expectRevert(SapperBoost.BadConfig.selector);
        new SapperBoost(address(sapr), address(gate), 36_501 days, EXIT, MAX_OPEN);
    }

    function test_boostLocksOneShareAToken() public {
        sapr.mint(alice, 400e18);
        vm.startPrank(alice);
        sapr.approve(address(boost), 400e18);
        vm.expectEmit(address(boost));
        emit Boosted(target, chain, alice, 400e18, 0);
        boost.boost(target, chain, 400e18);
        vm.stopPrank();
        _boost(bob, 100e18);

        assertEq(sapr.balanceOf(address(boost)), 500e18);
        assertEq(boost.boostOf(target, chain), 500e18);
        assertEq(boost.totalBoosted(), 500e18);
        (uint256 shares, uint256 assets) = boost.roundOf(target, chain, 0);
        assertEq(shares, 500e18);
        assertEq(assets, 500e18);
        assertEq(_worth(alice), 400e18);
        assertEq(_worth(bob), 100e18);
    }

    function test_boostRejectsEmptyInput() public {
        sapr.mint(alice, 1e18);
        vm.startPrank(alice);
        sapr.approve(address(boost), 1e18);
        vm.expectRevert(SapperBoost.ZeroTarget.selector);
        boost.boost(address(0), chain, 1e18);
        vm.expectRevert(SapperBoost.ZeroChainId.selector);
        boost.boost(target, 0, 1e18);
        vm.expectRevert(SapperBoost.ZeroAmount.selector);
        boost.boost(target, chain, 0);
        vm.stopPrank();
    }

    function test_withdrawNeedsTheNoticeThenPaysInFull() public {
        _boost(alice, 400e18);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.NoNotice.selector);
        boost.withdraw(target, chain);

        _request(alice);
        uint256 unlockAt = block.timestamp + NOTICE;
        vm.warp(unlockAt - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NoticeRunning.selector, unlockAt));
        boost.withdraw(target, chain);
        assertEq(boost.boostOf(target, chain), 400e18, "counts while in notice");

        vm.warp(unlockAt);
        assertEq(_withdraw(alice), 400e18);
        assertEq(sapr.balanceOf(alice), 400e18);
        assertEq(boost.boostOf(target, chain), 0);
        assertEq(boost.totalBoosted(), 0);
        (,, uint256 pending,) = boost.positionOf(alice, target, chain);
        assertEq(pending, 0);
    }

    function test_noticeLapsesAfterTheExitWindow() public {
        _boost(alice, 400e18);
        _request(alice);
        uint256 by = block.timestamp + NOTICE + EXIT;
        (,,, uint256 withdrawBy) = boost.positionOf(alice, target, chain);
        assertEq(withdrawBy, by);

        vm.warp(by + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NoticeLapsed.selector, by));
        boost.withdraw(target, chain);

        _request(alice);
        vm.warp(block.timestamp + NOTICE + EXIT);
        assertEq(_withdraw(alice), 400e18);
    }

    function test_boostingAgainCancelsTheNotice() public {
        _boost(alice, 400e18);
        _request(alice);
        _boost(alice, 100e18);
        vm.warp(block.timestamp + NOTICE);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.NoNotice.selector);
        boost.withdraw(target, chain);
        assertEq(_worth(alice), 500e18);
    }

    function test_cancelUnboost() public {
        _boost(alice, 400e18);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.NoNotice.selector);
        boost.cancelUnboost(target, chain);

        _request(alice);
        vm.prank(alice);
        boost.cancelUnboost(target, chain);
        vm.warp(block.timestamp + NOTICE);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.NoNotice.selector);
        boost.withdraw(target, chain);
    }

    function test_requestNeedsABoost() public {
        vm.prank(alice);
        vm.expectRevert(SapperBoost.NoBoost.selector);
        boost.requestUnboost(target, chain);
    }

    function test_checkpointOnlyWhileClaimedOrConfirmed() public {
        _boost(alice, 400e18);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotClaimed.selector, F1));
        boost.checkpoint(F1);

        _claim(F1);
        vm.expectEmit(address(boost));
        emit Checkpointed(F1, target, chain, 400e18);
        boost.checkpoint(F1);
        assertEq(boost.atStake(F1), 400e18);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.AlreadyCheckpointed.selector, F1));
        boost.checkpoint(F1);

        _claim(F2);
        _replay(F2, true, RESULT);
        uint256 snap = vm.snapshotState();
        boost.checkpoint(F2);
        vm.revertToState(snap);
        _rate(F2, Severity.High, ROOT_CAUSE);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotClaimed.selector, F2));
        boost.checkpoint(F2);
    }

    function test_criticalPaysTheWholeRoundAndSparesALateBoost() public {
        _boost(alice, 600e18);
        _boost(bob, 400e18);
        _open(F1);
        _boost(carol, 250e18);
        assertEq(boost.atStake(F1), 1_000e18, "late boost is not at stake");

        _settle(F1, Severity.Critical);
        address[] memory confirming = net.consensusCheckers(F1);
        vm.expectEmit(address(boost));
        emit Paid(F1, target, chain, 3, 1_000e18);
        assertEq(boost.pay(F1), 1_000e18);

        uint256 each = uint256(1_000e18) / 30;
        uint256 toWorkers = 1_000e18 - each * 3;
        uint256 toBreaker = toWorkers * 7_000 / 10_000;
        for (uint256 i; i < confirming.length; ++i) {
            assertEq(boost.owed(confirming[i]), each);
        }
        assertEq(boost.owed(breaker), toBreaker);
        assertEq(boost.owed(fixer), toWorkers - toBreaker);
        assertEq(boost.owed(treasury), 0, "no protocol cut");

        assertEq(_worth(alice), 0);
        assertEq(_worth(bob), 0);
        assertEq(_worth(carol), 250e18);
        assertEq(boost.boostOf(target, chain), 250e18);
        assertEq(sapr.balanceOf(address(boost)), 1_250e18);

        boost.collect(breaker);
        boost.collect(fixer);
        for (uint256 i; i < confirming.length; ++i) {
            boost.collect(confirming[i]);
        }
        assertEq(sapr.balanceOf(breaker), toBreaker);
        assertEq(sapr.balanceOf(address(boost)), 250e18);

        _request(carol);
        vm.warp(block.timestamp + NOTICE);
        assertEq(_withdraw(carol), 250e18);
        assertEq(sapr.balanceOf(address(boost)), 0);
    }

    function test_highAndMediumLowerEveryBoosterProRata() public {
        _boost(alice, 600e18);
        _boost(bob, 400e18);
        _open(F1);
        _settle(F1, Severity.High);
        assertEq(boost.pay(F1), 250e18);
        assertEq(_worth(alice), 450e18);
        assertEq(_worth(bob), 300e18);

        _open(F2);
        _settle(F2, Severity.Medium);
        assertEq(boost.pay(F2), 37.5e18);
        assertEq(_worth(alice), 427.5e18);
        assertEq(_worth(bob), 285e18);
        assertEq(boost.boostOf(target, chain), 712.5e18);
    }

    function test_lowPaysNothingAndFreesTheRound() public {
        _boost(alice, 600e18);
        _open(F1);
        _settle(F1, Severity.Low);
        assertEq(boost.pay(F1), 0);
        assertEq(_worth(alice), 600e18);
        assertEq(_held(alice), 0);
    }

    function test_payNeedsASettledFindingAndPaysOnce() public {
        _boost(alice, 600e18);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotOpen.selector, F1));
        boost.pay(F1);

        _open(F1);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotSettled.selector, F1));
        boost.pay(F1);
        _rate(F1, Severity.Critical, ROOT_CAUSE);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotSettled.selector, F1));
        boost.pay(F1);

        vm.warp(block.timestamp + 72 hours);
        pot.settle(F1);
        boost.pay(F1);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotOpen.selector, F1));
        boost.pay(F1);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotOpen.selector, F1));
        boost.release(F1);
    }

    function test_settledFindingWithoutACheckpointPaysNothing() public {
        _boost(alice, 600e18);
        _confirm(F1);
        _settle(F1, Severity.Critical);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotOpen.selector, F1));
        boost.pay(F1);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotClaimed.selector, F1));
        boost.checkpoint(F1);
        assertEq(_worth(alice), 600e18);
    }

    function test_failedReplayReleases() public {
        _boost(alice, 600e18);
        _claim(F1);
        boost.checkpoint(F1);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.FindingStillOpen.selector, F1));
        boost.release(F1);

        _replay(F1, false, RESULT);
        assertEq(uint8(gate.status(F1)), uint8(SapperSettlementGate.Status.Rejected));
        boost.release(F1);
        assertEq(_held(alice), 0);
        assertEq(boost.atStake(F1), 0);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NotOpen.selector, F1));
        boost.pay(F1);

        _request(alice);
        vm.warp(block.timestamp + NOTICE);
        assertEq(_withdraw(alice), 600e18);
    }

    function test_duplicateReleases() public {
        _boost(alice, 600e18);
        _confirm(F1);
        _rate(F1, Severity.High, ROOT_CAUSE);
        _claim(F2);
        boost.checkpoint(F2);
        _replay(F2, true, RESULT);
        _rate(F2, Severity.High, ROOT_CAUSE);
        assertEq(uint8(gate.status(F2)), uint8(SapperSettlementGate.Status.Rejected));
        boost.release(F2);
        assertEq(_held(alice), 0);
    }

    function test_expiredFindingReleases() public {
        _boost(alice, 600e18);
        _open(F1);
        vm.warp(block.timestamp + 30 days + 1);
        pot.reclaimExpired(F1);
        assertEq(uint8(gate.status(F1)), uint8(SapperSettlementGate.Status.Expired));
        boost.release(F1);
        assertEq(_held(alice), 0);
        assertEq(_worth(alice), 600e18);
    }

    function test_noticeGivenBeforeTheClaimStillPays() public {
        _boost(alice, 600e18);
        _request(alice);
        uint256 unlockAt = block.timestamp + NOTICE;
        vm.warp(unlockAt - 1 hours);
        _open(F1);
        _rate(F1, Severity.High, ROOT_CAUSE);
        assertEq(_held(alice), 600e18);

        vm.warp(unlockAt + 1 hours);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.HeldForFinding.selector);
        boost.withdraw(target, chain);

        // Review ends an hour before her window does, and the same request still serves.
        vm.warp(unlockAt + EXIT - 1 hours);
        pot.settle(F1);
        boost.pay(F1);
        assertEq(_withdraw(alice), 450e18);
    }

    function test_noticeGivenAfterTheClaimStaysLiable() public {
        _boost(alice, 600e18);
        _open(F1);
        _request(alice);
        vm.warp(block.timestamp + NOTICE);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.HeldForFinding.selector);
        boost.withdraw(target, chain);

        _settle(F1, Severity.Critical);
        boost.pay(F1);
        assertEq(_withdraw(alice), 0);
        assertEq(sapr.balanceOf(alice), 0);
    }

    function test_aHoldDoesNotStretchTheExitWindow() public {
        _boost(alice, 600e18);
        _request(alice);
        uint256 by = block.timestamp + NOTICE + EXIT;
        vm.warp(by - 2 days);
        _claim(F1);
        boost.checkpoint(F1);
        _replay(F1, false, RESULT);
        (,,, uint256 withdrawBy) = boost.positionOf(alice, target, chain);
        assertEq(withdrawBy, by);

        // The finding closes after her window has passed, so she asks again.
        vm.warp(by + 4 days);
        boost.release(F1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NoticeLapsed.selector, by));
        boost.withdraw(target, chain);

        _request(alice);
        vm.warp(block.timestamp + NOTICE);
        assertEq(_withdraw(alice), 600e18);
    }

    function test_holdAfterTheWindowClosedDoesNotReviveIt() public {
        _boost(alice, 600e18);
        _request(alice);
        uint256 by = block.timestamp + NOTICE + EXIT;
        vm.warp(by + 1 days);
        _claim(F1);
        boost.checkpoint(F1);
        _replay(F1, false, RESULT);
        boost.release(F1);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NoticeLapsed.selector, by));
        boost.withdraw(target, chain);
    }

    /// A boost made after a claim is not held, and an open finding gives it no longer to leave.
    function test_anOpenFindingKeepsNoWindowOpenForALateBoost() public {
        _boost(alice, 1_000e18);
        _open(F1);
        _boost(bob, 1_000e18);
        _request(bob);
        uint256 by = block.timestamp + NOTICE + EXIT;
        assertEq(_held(bob), 0);

        vm.warp(by + 1);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NoticeLapsed.selector, by));
        boost.withdraw(target, chain);
        assertEq(boost.boostOf(target, chain), 2_000e18);
    }

    /// Findings that come and go do not keep an old request alive.
    function test_releasesDoNotRestartTheWindow() public {
        _boost(alice, 1_000e18);
        _request(alice);
        uint256 by = block.timestamp + NOTICE + EXIT;
        vm.warp(by - 2 days);
        for (uint256 i; i < 3; ++i) {
            bytes32 id = keccak256(abi.encode("passing", i));
            _claim(id);
            boost.checkpoint(id);
            _replay(id, false, RESULT);
            boost.release(id);
            vm.warp(block.timestamp + 1 days);
        }
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SapperBoost.NoticeLapsed.selector, by));
        boost.withdraw(target, chain);
    }

    function test_eachFindingHoldsTheRoundsBeforeIt() public {
        _boost(alice, 1_000e18);
        _open(F1);
        _boost(bob, 1_000e18);
        _open(F2);
        _boost(carol, 1_000e18);

        assertEq(boost.atStake(F1), 1_000e18);
        assertEq(boost.atStake(F2), 2_000e18);
        (,, uint256 heldUpTo) = boost.poolOf(target, chain);
        assertEq(heldUpTo, 2);
        assertEq(_held(carol), 0);

        _rate(F2, Severity.High, keccak256("second cause"));
        _rate(F1, Severity.Critical, ROOT_CAUSE);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(F2);
        assertEq(boost.pay(F2), 500e18);
        assertEq(_worth(alice), 750e18);
        assertEq(_worth(bob), 750e18);
        assertEq(_held(bob), 0, "only the first finding still holds, and bob joined after it");
        assertEq(_held(alice), 750e18);

        pot.settle(F1);
        assertEq(boost.pay(F1), 750e18);
        assertEq(_worth(alice), 0);
        assertEq(_worth(bob), 750e18);
        assertEq(_worth(carol), 1_000e18);
        assertEq(boost.boostOf(target, chain), 1_750e18);
    }

    function test_lateBoosterLeavesWhileAnEarlierRoundIsHeld() public {
        _boost(alice, 1_000e18);
        _open(F1);
        _boost(bob, 500e18);
        _request(alice);
        _request(bob);
        vm.warp(block.timestamp + NOTICE);
        assertEq(_withdraw(bob), 500e18);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.HeldForFinding.selector);
        boost.withdraw(target, chain);
    }

    function test_boostOnBothSidesOfAClaimSplitsTheWithdrawal() public {
        _boost(alice, 1_000e18);
        _open(F1);
        _boost(alice, 500e18);
        assertEq(_worth(alice), 1_500e18);
        assertEq(_held(alice), 1_000e18);

        _request(alice);
        vm.warp(block.timestamp + NOTICE);
        assertEq(_withdraw(alice), 500e18);
        assertEq(_worth(alice), 1_000e18);

        // The same request covers the held part if the finding closes inside the window.
        _settle(F1, Severity.Medium);
        boost.pay(F1);
        assertEq(_withdraw(alice), 950e18);
        assertEq(boost.totalBoosted(), 0);
    }

    /// A Checker vote lowers the rating, and the boost pays the lower severity's fraction.
    function test_disputeLoweredSeverityPaysTheLowerFraction() public {
        // Three Checkers outside the replay round, so the dispute goes to a vote.
        for (uint256 i; i < 3; ++i) {
            _stake(string.concat("voter", vm.toString(i)), CHECKER_STAKE);
        }
        _boost(alice, 1_000e18);
        _open(F1);
        _rate(F1, Severity.Critical, ROOT_CAUSE);
        vm.prank(client);
        gate.dispute(F1, Severity.Medium, bytes32(0), keccak256("evidence"));
        assertEq(uint8(_status(F1)), uint8(SapperSettlementGate.Status.Disputed));

        address[] memory voters = _drawVote(F1);
        assertEq(voters.length, 3);
        for (uint256 i; i < voters.length; ++i) {
            bytes32 commitment =
                net.voteCommitmentOf(F1, voters[i], Ruling.Lower, Severity.Medium, _salt(F1, voters[i]));
            vm.prank(voters[i]);
            net.commitVote(F1, commitment);
        }
        for (uint256 i; i < voters.length; ++i) {
            vm.prank(voters[i]);
            net.revealVote(F1, Ruling.Lower, Severity.Medium, _salt(F1, voters[i]));
        }
        net.finalizeVote(F1);
        assertEq(uint8(gate.finding(F1).severity), uint8(Severity.Medium));
        // A held round stays held through the dispute: nothing could leave while the vote ran.
        assertEq(boost.atStake(F1), 1_000e18);

        pot.settle(F1);
        assertEq(boost.pay(F1), 50e18);
        assertEq(_worth(alice), 950e18);
    }

    function _rateWith(bytes32 id, Severity severity, address worker, uint16 share) internal {
        address[] memory workers = new address[](2);
        uint16[] memory bps = new uint16[](2);
        workers[0] = worker;
        workers[1] = breaker;
        bps[0] = share;
        bps[1] = 10_000 - share;
        vm.prank(keeper);
        gate.rate(id, severity, keccak256(abi.encode("cause", id)), workers, bps);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(id);
    }

    /// The account that registered the contract cannot be paid from a boost on it.
    function test_theContractsClientIsNotPaidFromItsBoost() public {
        _boost(alice, 600e18);
        _boost(bob, 400e18);
        _open(F1);
        _rateWith(F1, Severity.Critical, client, 5_000);

        uint256 each = uint256(1_000e18) / 30;
        uint256 toWorkers = 1_000e18 - each * 3;
        uint256 withheld = toWorkers * 5_000 / 10_000;
        assertEq(boost.pay(F1), 1_000e18 - withheld);
        assertEq(boost.owed(client), 0);
        assertEq(boost.owed(breaker), toWorkers - withheld);
        assertEq(boost.boostOf(target, chain), withheld, "the share stays with the boosters");
        assertEq(_worth(alice), withheld * 600 / 1_000);
        assertEq(_worth(bob), withheld * 400 / 1_000);
        assertEq(sapr.balanceOf(address(boost)), 1_000e18);
    }

    /// Nor can whoever owns the contract when the finding settles, though it never registered it.
    function test_theContractsCurrentOwnerIsNotPaidFromItsBoost() public {
        address newOwner = makeAddr("new owner");
        HandoverTarget vault = new HandoverTarget(client);
        vm.prank(client);
        scope.optIn(address(vault), chain, ROOT, disclosure, "");
        _boostOn(alice, address(vault), 1_000e18);
        _claimTier(F1, address(vault), 0);
        boost.checkpoint(F1);
        _replay(F1, true, RESULT);
        vm.prank(client);
        vault.handOver(newOwner);
        _rateWith(F1, Severity.High, newOwner, 10_000);

        uint256 each = uint256(250e18) / 30;
        assertEq(boost.pay(F1), each * 3, "only the checkers' tenth is paid");
        assertEq(boost.owed(newOwner), 0);
        assertEq(boost.boostOf(address(vault), chain), 1_000e18 - each * 3);
    }

    function test_aDefaultAdminIsNotPaidFromItsBoost() public {
        address second = makeAddr("second admin");
        RoleTarget vault = new RoleTarget(client);
        vm.startPrank(client);
        scope.optIn(address(vault), chain, ROOT, disclosure, "");
        vault.grantRole(bytes32(0), second);
        vm.stopPrank();
        _boostOn(alice, address(vault), 1_000e18);
        _claimTier(F1, address(vault), 0);
        boost.checkpoint(F1);
        _replay(F1, true, RESULT);
        _rateWith(F1, Severity.Critical, second, 2_500);

        uint256 each = uint256(1_000e18) / 30;
        uint256 toWorkers = 1_000e18 - each * 3;
        uint256 withheld = toWorkers * 2_500 / 10_000;
        assertEq(boost.pay(F1), 1_000e18 - withheld);
        assertEq(boost.owed(second), 0);
        assertEq(boost.owed(breaker), toWorkers - withheld);
    }

    /// A contract that burns gas when asked who owns it wastes a bounded amount and vetoes nothing.
    function test_aContractThatBurnsGasCannotStopOrVetoAPayout() public {
        HandoverTarget vault = new HandoverTarget(client);
        vm.prank(client);
        scope.optIn(address(vault), chain, ROOT, disclosure, "");
        _boostOn(alice, address(vault), 1_000e18);
        _claimTier(F1, address(vault), 0);
        boost.checkpoint(F1);
        _replay(F1, true, RESULT);
        _rate(F1, Severity.Critical, ROOT_CAUSE);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(F1);
        vault.setBurning(true);

        uint256 before = gasleft();
        assertEq(boost.pay{gas: 3_000_000}(F1), 1_000e18);
        assertLt(before - gasleft(), 1_500_000);
        assertGt(boost.owed(breaker), 0);
        assertGt(boost.owed(fixer), 0);
    }

    function test_boostOnAnUnwatchedContractIsARequest() public {
        address unwatched = address(new OwnedTarget(makeAddr("stranger")));
        assertFalse(scope.isInScope(unwatched, chain));
        _boostOn(alice, unwatched, 300e18);
        assertEq(boost.boostOf(unwatched, chain), 300e18);

        vm.startPrank(alice);
        boost.requestUnboost(unwatched, chain);
        vm.warp(block.timestamp + NOTICE);
        assertEq(boost.withdraw(unwatched, chain), 300e18);
        vm.stopPrank();
    }

    function test_collectPaysOnlyThePayee() public {
        _boost(alice, 1_000e18);
        _open(F1);
        _settle(F1, Severity.Critical);
        boost.pay(F1);
        uint256 due = boost.owed(breaker);

        vm.prank(alice);
        boost.collect(breaker);
        assertEq(sapr.balanceOf(breaker), due);
        assertEq(sapr.balanceOf(alice), 0);
        vm.expectRevert(SapperBoost.NothingOwed.selector);
        boost.collect(breaker);
    }

    function test_holderRewardsFollowTheBoost() public {
        address other = address(new OwnedTarget(client));
        _boost(alice, 600e18);
        _boostOn(bob, other, 400e18);

        vm.deal(address(this), 10 ether);
        sapr.accrue{value: 1 ether}(address(boost));
        assertEq(boost.claimTokenRewards(), 1 ether);
        assertEq(boost.pendingRewards(alice, target, chain), 0.6 ether);
        assertEq(boost.pendingRewards(bob, other, chain), 0.4 ether);

        // A High payout leaves alice 450 of 850 boosted, and later rewards follow that.
        _open(F1);
        _settle(F1, Severity.High);
        boost.pay(F1);
        sapr.accrue{value: 0.85 ether}(address(boost));
        boost.claimTokenRewards();
        assertEq(boost.pendingRewards(alice, target, chain), 1.05 ether);
        assertEq(boost.pendingRewards(bob, other, chain), 0.8 ether);

        vm.prank(alice);
        assertEq(boost.collectRewards(target, chain), 1.05 ether);
        assertEq(alice.balance, 1.05 ether);
        vm.prank(alice);
        vm.expectRevert(SapperBoost.NothingOwed.selector);
        boost.collectRewards(target, chain);

        vm.startPrank(bob);
        boost.requestUnboost(other, chain);
        vm.warp(block.timestamp + NOTICE);
        boost.withdraw(other, chain);
        assertEq(boost.collectRewards(other, chain), 0.8 ether);
        vm.stopPrank();
        assertEq(address(boost).balance, boost.rewardsReserved());
        assertEq(boost.rewardsReserved(), 0);
    }

    /// What accrued before a boost goes to the boosters who were there, however large the newcomer.
    function test_aNewBoostTakesNoneOfWhatAccruedBeforeIt() public {
        _boost(alice, 100e18);
        vm.warp(block.timestamp + 30 days);
        vm.deal(address(this), 1 ether);
        sapr.accrue{value: 1 ether}(address(boost));

        _boostOn(bob, makeAddr("unwatched"), 9_900e18);
        boost.claimTokenRewards();
        assertEq(boost.pendingRewards(alice, target, chain), 1 ether);
        assertEq(boost.pendingRewards(bob, makeAddr("unwatched"), chain), 0);
    }

    /// A booster who leaves takes what accrued up to the withdrawal.
    function test_withdrawalCountsWhatAccruedFirst() public {
        _boost(alice, 100e18);
        _boost(bob, 300e18);
        _request(alice);
        vm.warp(block.timestamp + NOTICE);
        vm.deal(address(this), 1 ether);
        sapr.accrue{value: 1 ether}(address(boost));

        _withdraw(alice);
        assertEq(boost.rewardsOwed(alice), 0.25 ether);
        assertEq(boost.pendingRewards(bob, target, chain), 0.75 ether);
    }

    function test_plainTokenAndDirectTransfersNeverStrand() public {
        MockSapr plain = new MockSapr();
        SapperBoost b = new SapperBoost(address(plain), address(gate), NOTICE, EXIT, MAX_OPEN);
        assertEq(b.claimTokenRewards(), 0);

        vm.deal(address(this), 1 ether);
        (bool ok,) = address(b).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(b.claimTokenRewards(), 0, "waits for a booster");

        plain.mint(alice, 100e18);
        vm.startPrank(alice);
        plain.approve(address(b), 100e18);
        b.boost(target, chain, 100e18);
        vm.stopPrank();
        assertEq(b.claimTokenRewards(), 1 ether);
        vm.prank(alice);
        assertEq(b.collectRewards(target, chain), 1 ether);
    }
}
