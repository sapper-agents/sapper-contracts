// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {ISapperBountyPot, Severity, priceOf} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";

contract SapperSettlementGateVoteTest is Fixture {
    bytes32 constant F = keccak256("finding-1");
    bytes32 constant G = keccak256("finding-2");
    bytes32 constant KNOWN = keccak256("prior audit, issue 4");
    address netTreasury = makeAddr("netTreasury");

    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        net.setTreasury(netTreasury);
    }

    function test_disputeOpensAVoteOutsideTheReplayAndTheWorkers() public {
        _morecheckers(5);
        _stakeAs(breaker, CHECKER_STAKE);
        _stakeAs(fixer, CHECKER_STAKE);
        _review(F, Severity.Critical);
        address[] memory replayed = net.round(F).assigned;

        _dispute(F, Severity.Medium, 0);
        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Disputed));
        SapperSettlementGate.Dispute memory d = gate.disputeOf(F);
        assertEq(uint8(d.stage), uint8(SapperSettlementGate.DisputeStage.Voting));
        assertEq(d.evidenceHash, EVIDENCE);

        address[] memory voters = net.voteRound(F).assigned;
        assertEq(voters.length, 5);
        for (uint256 i; i < voters.length; ++i) {
            assertTrue(voters[i] != breaker && voters[i] != fixer);
            for (uint256 j; j < replayed.length; ++j) {
                assertTrue(voters[i] != replayed[j]);
            }
        }
        vm.warp(gate.finding(F).reviewEndsAt + 1);
        vm.expectRevert(abi.encodeWithSelector(SapperBountyPot.NotSettleable.selector, F));
        pot.settle(F);
    }

    /// Four Checkers besides the client are left after the replay, so a vote that could draw the client would
    /// draw all five.
    function test_theClientNeverVotesOnItsOwnDispute() public {
        _morecheckers(4);
        _stakeAs(client, CHECKER_STAKE);
        _review(F, Severity.Critical);
        _dispute(F, Severity.Medium, 0);

        address[] memory voters = net.voteRound(F).assigned;
        assertEq(voters.length, 3);
        for (uint256 i; i < voters.length; ++i) {
            assertTrue(voters[i] != client);
        }
        assertFalse(net.ballotOf(F, client).assigned);
    }

    /// Two Checkers besides the client are left after the replay, too few for a vote.
    function test_aDisputeWithTooFewVotersBesidesTheClientGoesToTheResolver() public {
        _morecheckers(2);
        _stakeAs(client, CHECKER_STAKE);
        _review(F, Severity.Critical);
        vm.prank(client);
        gate.dispute(F, Severity.Medium, 0, EVIDENCE);

        assertEq(uint8(gate.disputeOf(F).stage), uint8(SapperSettlementGate.DisputeStage.Fallback));
        assertEq(net.pendingVote(F).seedBlock, 0);
        vm.prank(resolver);
        gate.resolve(F, Severity.Medium, false);
        assertEq(uint8(gate.disputeOf(F).stage), uint8(SapperSettlementGate.DisputeStage.Resolved));
    }

    function test_voteReRatesAndSettlesTheNewAmount() public {
        _morecheckers(5);
        _review(F, Severity.Critical);
        assertEq(pot.lockedBalance(client), 10_000e6);
        assertEq(pot.unlockedBalance(client), 0);

        _dispute(F, Severity.Medium, 0);
        _ballots(F, Ruling.Lower, Severity.High);
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.DisputeVoted(F, Ruling.Lower, Severity.High);
        vm.expectEmit(address(pot));
        emit SapperBountyPot.LockAdjusted(F, Severity.High, 10_000e6, 2_500e6, pot.lockOf(F).expiry);
        net.finalizeVote(F);

        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Review));
        assertEq(uint8(gate.disputeOf(F).stage), uint8(SapperSettlementGate.DisputeStage.Voted));
        assertEq(uint8(gate.finding(F).severity), uint8(Severity.High));
        assertEq(pot.lockOf(F).amount, 2_500e6);
        assertEq(pot.lockedBalance(client), 2_500e6);
        assertEq(pot.unlockedBalance(client), 7_500e6);
        assertTrue(gate.settleable(F));

        vm.prank(client);
        pot.withdraw(7_500e6);
        pot.settle(F);
        assertEq(pot.earningsOf(breaker), 2_500e6 * 8 / 10 * 7 / 10);
        assertEq(pot.earningsOf(fixer), 2_500e6 * 8 / 10 * 3 / 10);
        assertEq(pot.earningsOf(address(burn)), 125e6);
        assertEq(usdg.balanceOf(address(pot)), 2_500e6);
        assertEq(usdg.balanceOf(netTreasury), 0);
    }

    function test_voteRejectsADuplicateAndReleasesEverything() public {
        _morecheckers(5);
        _review(F, Severity.High);
        _dispute(F, Severity.Low, KNOWN);
        _voteAll(F, Ruling.Duplicate, Severity.Low);

        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(uint8(pot.lockOf(F).status), uint8(ISapperBountyPot.LockStatus.Released));
        assertEq(pot.unlockedBalance(client), 10_000e6);
        assertEq(pot.lockedBalance(client), 0);
        vm.expectRevert(abi.encodeWithSelector(SapperBountyPot.NotLocked.selector, F));
        pot.settle(F);
        assertEq(pot.earningsOf(breaker), 0);

        _confirm(G);
        _rate(G, Severity.High, ROOT_CAUSE);
        assertEq(uint8(_status(G)), uint8(SapperSettlementGate.Status.Review));
    }

    function test_voteKeepsTheRatingAndSettlesAtOnce() public {
        _morecheckers(5);
        _review(F, Severity.High);
        uint64 reviewEndsAt = gate.finding(F).reviewEndsAt;
        _dispute(F, Severity.Low, 0);
        _voteAll(F, Ruling.Keep, Severity.Low);

        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Review));
        assertLt(gate.finding(F).reviewEndsAt, reviewEndsAt);
        assertEq(pot.lockOf(F).amount, 2_500e6);
        pot.settle(F);
        assertEq(pot.earningsOf(breaker), 1_400e6);

        vm.prank(client);
        vm.expectRevert(
            abi.encodeWithSelector(SapperSettlementGate.BadStatus.selector, F, SapperSettlementGate.Status.Settled)
        );
        gate.dispute(F, Severity.Low, 0, EVIDENCE);
        _drawVote(F);
    }

    function test_votersAgainstTheMajorityAreSlashed() public {
        _morecheckers(5);
        _review(F, Severity.Critical);
        _dispute(F, Severity.High, 0);
        address[] memory v = net.voteRound(F).assigned;
        _cast(F, v[0], Ruling.Lower, Severity.High, true);
        _cast(F, v[1], Ruling.Lower, Severity.High, true);
        _cast(F, v[2], Ruling.Lower, Severity.High, true);
        _cast(F, v[3], Ruling.Keep, Severity.Critical, true);
        _cast(F, v[4], Ruling.Keep, Severity.Critical, false);
        _closeVote(F);

        assertEq(uint8(gate.finding(F).severity), uint8(Severity.High));
        for (uint256 i; i < 3; ++i) {
            assertEq(net.checkerOf(v[i]).stake, CHECKER_STAKE);
        }
        assertEq(net.checkerOf(v[3]).stake, CHECKER_STAKE * 9 / 10);
        assertEq(net.checkerOf(v[4]).stake, CHECKER_STAKE * 9 / 10);
        assertEq(usdg.balanceOf(netTreasury), CHECKER_STAKE * 2 / 10);
    }

    function test_anEvenSplitGoesTheClientsWay() public {
        _morecheckers(5);
        _review(F, Severity.Critical);
        _dispute(F, Severity.Medium, 0);
        address[] memory v = net.voteRound(F).assigned;
        _cast(F, v[0], Ruling.Keep, Severity.Critical, true);
        _cast(F, v[1], Ruling.Keep, Severity.Critical, true);
        _cast(F, v[2], Ruling.Lower, Severity.Medium, true);
        _cast(F, v[3], Ruling.Lower, Severity.Medium, true);
        _cast(F, v[4], Ruling.Keep, Severity.Critical, false);
        _closeVote(F);

        assertEq(uint8(gate.finding(F).severity), uint8(Severity.Medium));
        assertEq(pot.lockOf(F).amount, 500e6);
        assertEq(pot.unlockedBalance(client), 9_500e6);
        for (uint256 i; i < 4; ++i) {
            assertEq(net.checkerOf(v[i]).stake, CHECKER_STAKE);
        }
    }

    function test_noQuorumHandsTheDisputeToTheResolverForItsWindow() public {
        _morecheckers(5);
        _review(F, Severity.Critical);
        _dispute(F, Severity.High, 0);

        vm.prank(resolver);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.NotEscalated.selector, F));
        gate.resolve(F, Severity.High, false);

        address[] memory v = net.voteRound(F).assigned;
        _cast(F, v[0], Ruling.Lower, Severity.High, true);
        _cast(F, v[1], Ruling.Lower, Severity.High, true);
        for (uint256 i = 2; i < 5; ++i) {
            _cast(F, v[i], Ruling.Lower, Severity.High, false);
        }
        _revealPending(F);
        uint64 deadline = uint64(block.timestamp) + gate.resolverWindow();
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.DisputeEscalated(F, deadline);
        net.finalizeVote(F);

        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Disputed));
        SapperSettlementGate.Dispute memory d = gate.disputeOf(F);
        assertEq(uint8(d.stage), uint8(SapperSettlementGate.DisputeStage.Fallback));
        assertEq(d.resolverDeadline, deadline);
        assertEq(pot.lockOf(F).amount, 10_000e6);

        vm.expectRevert(SapperSettlementGate.NotResolver.selector);
        gate.resolve(F, Severity.High, false);
        vm.warp(deadline);
        vm.prank(resolver);
        gate.resolve(F, Severity.High, false);
        assertEq(uint8(gate.disputeOf(F).stage), uint8(SapperSettlementGate.DisputeStage.Resolved));
        assertEq(pot.lockOf(F).amount, 2_500e6);
        pot.settle(F);
    }

    function test_theResolverCannotActAfterItsWindow() public {
        _review(F, Severity.Critical);
        _dispute(F, Severity.High, 0);
        assertEq(uint8(gate.disputeOf(F).stage), uint8(SapperSettlementGate.DisputeStage.Fallback));
        uint64 deadline = gate.disputeOf(F).resolverDeadline;
        assertEq(deadline, block.timestamp + 3 days);
        assertEq(net.voteRound(F).assigned.length, 0);

        vm.warp(deadline + 1);
        vm.prank(resolver);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.ResolverWindowClosed.selector, deadline));
        gate.resolve(F, Severity.High, true);

        vm.warp(pot.lockOf(F).expiry + 1);
        pot.reclaimExpired(F);
        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Expired));
        assertEq(pot.unlockedBalance(client), 10_000e6);
    }

    function test_refundAndWithdrawNeverWaitForAnOpenVote() public {
        _morecheckers(5);
        vm.startPrank(owner);
        gate.setReviewWindow(1 hours);
        gate.setSettleGrace(1);
        net.setWindows(1 days, 1 days);
        vm.stopPrank();
        _fund(client, 12_000e6);
        _confirm(F);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        _dispute(F, Severity.Low, 0);
        address[] memory v = net.voteRound(F).assigned;
        for (uint256 i; i < 5; ++i) {
            bytes32 commitment = net.voteCommitmentOf(F, v[i], Ruling.Keep, Severity.Critical, _salt(F, v[i]));
            vm.prank(v[i]);
            net.commitVote(F, commitment);
        }

        vm.prank(client);
        pot.withdraw(2_000e6);
        vm.warp(pot.lockOf(F).expiry + 1);
        assertFalse(net.voteRound(F).finalized);
        vm.prank(makeAddr("anyone"));
        pot.reclaimExpired(F);
        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Expired));
        vm.prank(client);
        pot.withdraw(10_000e6);
        assertEq(usdg.balanceOf(client), 12_000e6);
        assertEq(usdg.balanceOf(address(pot)), 0);

        vm.prank(v[0]);
        net.revealVote(F, Ruling.Keep, Severity.Critical, _salt(F, v[0]));
        vm.warp(net.voteRound(F).revealEnd + 1);
        net.finalizeVote(F);
        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Expired));
        assertEq(uint8(gate.disputeOf(F).stage), uint8(SapperSettlementGate.DisputeStage.Voting));
        for (uint256 i; i < 5; ++i) {
            assertEq(net.checkerOf(v[i]).openRounds, 0);
            assertEq(net.checkerOf(v[i]).stake, i == 0 ? CHECKER_STAKE : CHECKER_STAKE * 9 / 10);
        }
    }

    function test_aVoteClosedAfterTheLockExpiredLeavesItToTheRefund() public {
        _morecheckers(5);
        vm.prank(owner);
        gate.setSettleGrace(1);
        _review(F, Severity.Critical);
        _dispute(F, Severity.Low, KNOWN);
        address[] memory v = net.voteRound(F).assigned;
        for (uint256 i; i < 5; ++i) {
            _cast(F, v[i], Ruling.Duplicate, Severity.Low, true);
        }
        vm.warp(pot.lockOf(F).expiry);
        net.finalizeVote(F);

        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Disputed));
        assertEq(uint8(pot.lockOf(F).status), uint8(ISapperBountyPot.LockStatus.Locked));
        vm.warp(block.timestamp + 1);
        pot.reclaimExpired(F);
        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Expired));
        assertEq(pot.unlockedBalance(client), 10_000e6);
    }

    function test_disputeClaimGuards() public {
        _morecheckers(5);
        _review(F, Severity.High);
        vm.startPrank(client);
        vm.expectRevert(SapperSettlementGate.NothingToDispute.selector);
        gate.dispute(F, Severity.High, 0, EVIDENCE);
        _drawVote(F);
        vm.expectRevert(SapperSettlementGate.NothingToDispute.selector);
        gate.dispute(F, Severity.Critical, 0, EVIDENCE);
        _drawVote(F);
        vm.expectRevert(SapperSettlementGate.NoEvidence.selector);
        gate.dispute(F, Severity.Low, 0, 0);
        _drawVote(F);
        gate.dispute(F, Severity.Critical, KNOWN, EVIDENCE);
        _drawVote(F);
        vm.expectRevert(
            abi.encodeWithSelector(SapperSettlementGate.BadStatus.selector, F, SapperSettlementGate.Status.Disputed)
        );
        gate.dispute(F, Severity.Low, 0, EVIDENCE);
        _drawVote(F);
        vm.stopPrank();
        SapperCheckerNet.VoteRound memory v = net.voteRound(F);
        assertEq(v.claim, 0);

        _fund(client, 10_000e6);
        _confirm(G);
        _rate(G, Severity.Low, keccak256("cosmetic"));
        vm.prank(client);
        vm.expectRevert(SapperSettlementGate.NothingToDispute.selector);
        gate.dispute(G, Severity.Low, 0, EVIDENCE);
        _drawVote(G);
    }

    function test_onDisputeVoteIsCheckerNetOnly() public {
        vm.expectRevert(SapperSettlementGate.NotCheckerNet.selector);
        gate.onDisputeVote(F, true, Ruling.Duplicate, Severity.Low);
    }

    function test_resolverWindowConfig() public {
        vm.startPrank(owner);
        vm.expectRevert(SapperSettlementGate.BadConfig.selector);
        gate.setResolverWindow(0);
        vm.expectRevert(SapperSettlementGate.BadConfig.selector);
        gate.setResolverWindow(15 days);
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.ResolverWindowSet(1 days);
        gate.setResolverWindow(1 days);
        vm.stopPrank();
        assertEq(gate.resolverWindow(), 1 days);
        vm.prank(resolver);
        vm.expectRevert();
        gate.setResolverWindow(2 days);
    }

    /// Whatever the table, the rating and the vote, a re-lock moves exactly the difference from
    /// locked to unlocked and the pot's balance stays equal to what it owes.
    function testFuzz_reLockConservesThePot(
        uint128 crit,
        uint128 high,
        uint128 med,
        uint128 low,
        uint96 funded,
        uint8 rated,
        uint8 voted,
        uint8 ruling
    ) public {
        _morecheckers(5);
        funded = uint96(bound(funded, 0, 1e15));
        crit = uint128(bound(crit, 0, 2e15));
        high = uint128(bound(high, 0, crit));
        med = uint128(bound(med, 0, high));
        ISapperBountyPot.Table memory t = ISapperBountyPot.Table(crit, high, med, uint128(bound(low, 0, med)));
        _fund(client, funded);
        _table(t.crit, t.high, t.med, t.low);
        Severity r = Severity(bound(rated, 0, 3));
        _confirm(F);
        _rate(F, r, ROOT_CAUSE);

        Ruling ballot = Ruling(bound(ruling, 0, 2));
        if (ballot == Ruling.Lower && r == Severity.Low) ballot = Ruling.Duplicate;
        Severity v = Severity(bound(voted, 0, r == Severity.Low ? 0 : uint8(r) - 1));
        _dispute(F, Severity.Low, ballot == Ruling.Duplicate || r == Severity.Low ? KNOWN : bytes32(0));

        uint256 lockedBefore = pot.lockOf(F).amount;
        uint256 unlockedBefore = pot.unlockedBalance(client);
        _voteAll(F, ballot, v);
        uint256 lockedAfter = pot.lockedBalance(client);
        uint256 unlockedAfter = pot.unlockedBalance(client);

        assertEq(unlockedAfter - unlockedBefore, lockedBefore - lockedAfter);
        assertEq(unlockedAfter + lockedAfter, funded);
        assertEq(usdg.balanceOf(address(pot)), funded);
        if (ballot == Ruling.Duplicate) {
            assertEq(lockedAfter, 0);
            return;
        }
        Severity finalSeverity = ballot == Ruling.Keep ? r : v;
        uint256 price = priceOf(t, finalSeverity);
        assertEq(lockedAfter, price < lockedBefore ? price : lockedBefore);

        pot.settle(F);
        uint256 credited =
            pot.earningsOf(breaker) + pot.earningsOf(fixer) + pot.earningsOf(treasury) + pot.earningsOf(address(burn));
        address[] memory paid = net.consensusCheckers(F);
        for (uint256 i; i < paid.length; ++i) {
            credited += pot.earningsOf(paid[i]);
        }
        assertEq(credited, lockedAfter);
        assertEq(usdg.balanceOf(address(pot)), unlockedAfter + credited);
    }

    function testFuzz_unlockedStaysWithdrawableDuringAVote(uint96 funded, uint96 request, uint8 cast) public {
        _morecheckers(5);
        funded = uint96(bound(funded, 1, 1e14));
        _fund(client, funded);
        _confirm(F);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        _dispute(F, Severity.Medium, 0);
        address[] memory v = net.voteRound(F).assigned;
        cast = uint8(bound(cast, 0, 5));
        for (uint256 i; i < cast; ++i) {
            bytes32 commitment = net.voteCommitmentOf(F, v[i], Ruling.Keep, Severity.Critical, _salt(F, v[i]));
            vm.prank(v[i]);
            net.commitVote(F, commitment);
        }
        uint256 unlocked = pot.unlockedBalance(client);
        request = uint96(bound(request, 0, unlocked));
        vm.prank(client);
        pot.withdraw(request);
        vm.prank(client);
        pot.withdraw(unlocked - request);
        assertEq(usdg.balanceOf(client), unlocked);
        assertEq(usdg.balanceOf(address(pot)), pot.lockedBalance(client));
    }

    function _morecheckers(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            checkers.push(_stake(string.concat("voter", vm.toString(i)), CHECKER_STAKE));
        }
    }

    function _review(bytes32 id, Severity severity) internal {
        _fund(client, 10_000e6);
        _confirm(id);
        _rate(id, severity, ROOT_CAUSE);
    }

    function _dispute(bytes32 id, Severity severity, bytes32 duplicateOf) internal {
        vm.prank(client);
        gate.dispute(id, severity, duplicateOf, EVIDENCE);
        _drawVote(id);
    }

    function _cast(bytes32 id, address c, Ruling ruling, Severity severity, bool reveal) internal {
        bytes32 commitment = net.voteCommitmentOf(id, c, ruling, severity, _salt(id, c));
        vm.prank(c);
        net.commitVote(id, commitment);
        if (!reveal) return;
        _pendingReveals.push(Pending(c, ruling, severity));
    }

    struct Pending {
        address checker;
        Ruling ruling;
        Severity severity;
    }

    Pending[] _pendingReveals;

    function _closeVote(bytes32 id) internal {
        _revealPending(id);
        net.finalizeVote(id);
    }

    function _revealPending(bytes32 id) internal {
        vm.warp(block.timestamp + 5 minutes + 1);
        for (uint256 i; i < _pendingReveals.length; ++i) {
            Pending memory p = _pendingReveals[i];
            vm.prank(p.checker);
            net.revealVote(id, p.ruling, p.severity, _salt(id, p.checker));
        }
        delete _pendingReveals;
        vm.warp(block.timestamp + 31 minutes);
    }

    function _voteAll(bytes32 id, Ruling ruling, Severity severity) internal {
        _ballots(id, ruling, severity);
        net.finalizeVote(id);
    }

    function _ballots(bytes32 id, Ruling ruling, Severity severity) internal {
        address[] memory v = net.voteRound(id).assigned;
        for (uint256 i; i < v.length; ++i) {
            bytes32 commitment = net.voteCommitmentOf(id, v[i], ruling, severity, _salt(id, v[i]));
            vm.prank(v[i]);
            net.commitVote(id, commitment);
        }
        for (uint256 i; i < v.length; ++i) {
            vm.prank(v[i]);
            net.revealVote(id, ruling, severity, _salt(id, v[i]));
        }
    }
}
