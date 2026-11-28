// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";
import {MockUSDG} from "./mocks/Mocks.sol";
import {MockGate} from "./mocks/MockGate.sol";

contract SapperCheckerNetVoteTest is Test {
    MockUSDG usdg;
    MockGate gate;
    SapperCheckerNet net;

    address treasury = makeAddr("treasury");
    address breaker = makeAddr("breaker");
    uint256 constant MIN = 100e6;
    uint256 constant STAKE = 1_000e6;
    bytes32 constant F = keccak256("finding");
    bytes32 constant H = keccak256("result");

    address[] pool;
    address[] replayers;

    function setUp() public {
        usdg = new MockUSDG();
        gate = new MockGate();
        net = new SapperCheckerNet(address(usdg), treasury, MIN, address(this));
        net.setGate(address(gate));
        gate.setCheckerNet(net);
    }

    function test_voteDrawsFiveOutsideTheReplayAndTheExcluded() public {
        _checkers(10);
        _replayed(F);
        _stakeAs(breaker, STAKE);

        address[] memory drawn = _openVote(F, Severity.Critical, Ruling.Lower, Severity.Medium, breaker);
        assertEq(drawn.length, 5);
        for (uint256 i; i < 5; ++i) {
            assertTrue(drawn[i] != breaker);
            assertFalse(_in(replayers, drawn[i]));
            assertTrue(net.ballotOf(F, drawn[i]).assigned);
            assertEq(net.checkerOf(drawn[i]).openRounds, 1);
            for (uint256 j; j < i; ++j) {
                assertTrue(drawn[i] != drawn[j]);
            }
        }
        SapperCheckerNet.VoteRound memory v = net.voteRound(F);
        assertEq(v.commitEnd, block.timestamp + 5 minutes);
        assertEq(v.revealEnd, block.timestamp + 35 minutes);
        assertEq(uint8(v.rated), uint8(Severity.Critical));
        assertEq(v.claim, uint8(Severity.Medium) + 1);
    }

    function test_voteFallsBackToThreeWhenFewerThanFiveAreEligible() public {
        _checkers(7);
        _replayed(F);
        assertEq(_openVote(F, Severity.High, Ruling.Duplicate, Severity.Low, address(0)).length, 3);

        bytes32 g = keccak256("finding-2");
        _replayed(g);
        _checker("extra", STAKE);
        assertEq(_openVote(g, Severity.High, Ruling.Duplicate, Severity.Low, address(0)).length, 5);
    }

    function test_voteOpensNothingBelowThreeEligible() public {
        _checkers(5);
        _replayed(F);
        assertEq(_openVote(F, Severity.High, Ruling.Lower, Severity.Low, address(0)).length, 0);
        assertEq(net.voteRound(F).assigned.length, 0);
        for (uint256 i; i < pool.length; ++i) {
            assertEq(net.checkerOf(pool[i]).openRounds, 0);
        }
        vm.prank(pool[0]);
        vm.expectRevert(SapperCheckerNet.NotAssigned.selector);
        net.commitVote(F, keccak256("x"));
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NoVote.selector, F));
        net.finalizeVote(F);
    }

    function test_voteGuards() public {
        _checkers(8);
        _replayed(F);
        vm.expectRevert(SapperCheckerNet.NotGate.selector);
        net.openVote(F, Severity.High, Ruling.Lower, Severity.Low, new address[](0));
        address[] memory v = _openVote(F, Severity.High, Ruling.Lower, Severity.Low, address(0));
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.VoteExists.selector, F));
        _openVote(F, Severity.High, Ruling.Lower, Severity.Low, address(0));

        vm.prank(replayers[0]);
        vm.expectRevert(SapperCheckerNet.NotAssigned.selector);
        net.commitVote(F, keccak256("x"));

        bytes32 commitment = net.voteCommitmentOf(F, v[0], Ruling.Keep, Severity.High, _salt(v[0]));
        vm.startPrank(v[0]);
        vm.expectRevert(SapperCheckerNet.EmptyCommitment.selector);
        net.commitVote(F, bytes32(0));
        net.commitVote(F, commitment);
        vm.expectRevert(SapperCheckerNet.AlreadyCommitted.selector);
        net.commitVote(F, commitment);
        vm.expectRevert(SapperCheckerNet.RevealNotOpen.selector);
        net.revealVote(F, Ruling.Keep, Severity.High, _salt(v[0]));
        vm.stopPrank();

        vm.prank(v[1]);
        vm.expectRevert(SapperCheckerNet.NotCommitted.selector);
        net.revealVote(F, Ruling.Keep, Severity.High, _salt(v[1]));

        vm.expectRevert(SapperCheckerNet.VoteStillOpen.selector);
        net.finalizeVote(F);

        vm.warp(block.timestamp + 5 minutes + 1);
        vm.prank(v[1]);
        vm.expectRevert(SapperCheckerNet.CommitClosed.selector);
        net.commitVote(F, keccak256("late"));

        vm.startPrank(v[0]);
        vm.expectRevert(SapperCheckerNet.CommitmentMismatch.selector);
        net.revealVote(F, Ruling.Lower, Severity.Low, _salt(v[0]));
        net.revealVote(F, Ruling.Keep, Severity.High, _salt(v[0]));
        vm.expectRevert(SapperCheckerNet.AlreadyRevealed.selector);
        net.revealVote(F, Ruling.Keep, Severity.High, _salt(v[0]));
        vm.stopPrank();

        vm.warp(block.timestamp + 30 minutes);
        net.finalizeVote(F);
        vm.expectRevert(SapperCheckerNet.AlreadyFinalized.selector);
        net.finalizeVote(F);
    }

    function test_unanimousLowerFinalizesEarlyWithoutSlashing() public {
        address[] memory v = _vote(F, Severity.Critical, Ruling.Lower, Severity.Medium);
        for (uint256 i; i < 5; ++i) {
            _commit(F, v[i], Ruling.Lower, Severity.High);
        }
        for (uint256 i; i < 5; ++i) {
            _reveal(F, v[i], Ruling.Lower, Severity.High);
        }
        net.finalizeVote(F);

        _expectRuling(F, true, Ruling.Lower, Severity.High);
        (bool finalized, bool quorum,,, uint8 revealed, uint128 support) = net.voteResult(F);
        assertTrue(finalized && quorum);
        assertEq(revealed, 5);
        assertEq(support, 5 * 3 * MIN);
        assertEq(net.voteRound(F).revealedWeight, 5 * 3 * MIN);
        assertEq(usdg.balanceOf(treasury), 0);
        for (uint256 i; i < 5; ++i) {
            assertEq(net.checkerOf(v[i]).stake, STAKE);
            assertEq(net.checkerOf(v[i]).openRounds, 0);
        }
    }

    function test_majoritySlashesTheMinority() public {
        address[] memory v = _vote(F, Severity.High, Ruling.Lower, Severity.Low);
        _castAll(F, v, [uint8(4), 4, 4, 1, 1], 5);
        _expectRuling(F, true, Ruling.Keep, Severity.High);
        for (uint256 i; i < 3; ++i) {
            assertEq(net.checkerOf(v[i]).stake, STAKE);
        }
        for (uint256 i = 3; i < 5; ++i) {
            assertEq(net.checkerOf(v[i]).stake, STAKE * 9 / 10);
            assertEq(net.checkerOf(v[i]).strikes, 1);
        }
        assertEq(usdg.balanceOf(treasury), STAKE * 2 / 10);
    }

    function test_duplicateMajorityRejects() public {
        address[] memory v = _vote(F, Severity.High, Ruling.Duplicate, Severity.Low);
        _castAll(F, v, [uint8(0), 0, 0, 0, 4], 5);
        _expectRuling(F, true, Ruling.Duplicate, Severity.High);
        assertEq(net.checkerOf(v[4]).stake, STAKE * 9 / 10);
        assertEq(usdg.balanceOf(treasury), STAKE / 10);
    }

    function test_evenSplitResolvesTowardTheClaim() public {
        address[] memory v = _vote(F, Severity.Critical, Ruling.Lower, Severity.Medium);
        _castAll(F, v, [uint8(5), 5, 2, 2, 0], 4);
        _expectRuling(F, true, Ruling.Lower, Severity.Medium);
        for (uint256 i; i < 4; ++i) {
            assertEq(net.checkerOf(v[i]).stake, STAKE);
        }
        assertEq(net.checkerOf(v[4]).stake, STAKE * 9 / 10);
    }

    function test_threeWaySplitTakesTheMedianAndSlashesNobodyWhoRevealed() public {
        address[] memory v = _vote(F, Severity.Critical, Ruling.Lower, Severity.Low);
        _castAll(F, v, [uint8(5), 5, 3, 2, 1], 5);
        _expectRuling(F, true, Ruling.Lower, Severity.High);
        assertEq(usdg.balanceOf(treasury), 0);
    }

    function test_ballotBeyondTheClaimCountsAsTheClaim() public {
        address[] memory v = _vote(F, Severity.Critical, Ruling.Lower, Severity.Medium);
        _castAll(F, v, [uint8(1), 1, 0, 2, 1], 5);
        _expectRuling(F, true, Ruling.Lower, Severity.Medium);
        assertEq(usdg.balanceOf(treasury), 0);
        assertEq(net.ballotOf(F, v[2]).option, uint8(Severity.Medium) + 1);
        assertEq(uint8(net.ballotOf(F, v[2]).ruling), uint8(Ruling.Duplicate));
    }

    function test_loweringToTheRatingOrAboveCountsAsKeep() public {
        address[] memory v = _vote(F, Severity.High, Ruling.Lower, Severity.Low);
        for (uint256 i; i < 5; ++i) {
            _commit(F, v[i], Ruling.Lower, i < 3 ? Severity.Critical : Severity.High);
        }
        for (uint256 i; i < 5; ++i) {
            _reveal(F, v[i], Ruling.Lower, i < 3 ? Severity.Critical : Severity.High);
        }
        net.finalizeVote(F);
        _expectRuling(F, true, Ruling.Keep, Severity.High);
        assertEq(usdg.balanceOf(treasury), 0);
    }

    function test_noQuorumSlashesOnlyTheSilent() public {
        address[] memory v = _vote(F, Severity.High, Ruling.Lower, Severity.Low);
        _castAll(F, v, [uint8(3), 1, 0, 0, 0], 2);
        _expectRuling(F, false, Ruling.Keep, Severity.High);
        assertEq(net.checkerOf(v[0]).stake, STAKE);
        assertEq(net.checkerOf(v[1]).stake, STAKE);
        for (uint256 i = 2; i < 5; ++i) {
            assertEq(net.checkerOf(v[i]).stake, STAKE * 9 / 10);
        }
        (, bool quorum,,, uint8 revealed,) = net.voteResult(F);
        assertFalse(quorum);
        assertEq(revealed, 2);
    }

    function test_voteHoldsStakeUntilFinalized() public {
        address[] memory v = _vote(F, Severity.High, Ruling.Lower, Severity.Low);
        vm.prank(v[0]);
        net.requestUnstake(STAKE);
        vm.warp(block.timestamp + 7 days);
        vm.prank(v[0]);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.AssignedToOpenRound.selector, 1));
        net.withdrawStake();

        net.finalizeVote(F);
        vm.prank(v[0]);
        net.withdrawStake();
        assertEq(usdg.balanceOf(v[0]), STAKE * 9 / 10);
    }

    function test_weightIsFreeStakeCappedAtThreeTimesTheMinimum() public {
        address whale = _checker("whale", 100 * MIN);
        address mid = _checker("mid", 2 * MIN);
        address thin = _checker("thin", MIN);
        assertEq(net.weightOf(whale), 3 * MIN);
        assertEq(net.weightOf(mid), 2 * MIN);
        assertEq(net.weightOf(thin), MIN);
        assertEq(net.weightOf(makeAddr("stranger")), 0);

        vm.prank(whale);
        net.requestUnstake(98 * MIN);
        assertEq(net.weightOf(whale), 2 * MIN);
        vm.prank(thin);
        net.requestUnstake(1);
        assertEq(net.weightOf(thin), 0);
    }

    function test_heavierVotersOutweighAHeadCount() public {
        address[] memory v = _weightedVote([uint256(3 * MIN), 3 * MIN, MIN, MIN, MIN]);
        _castBy(v, [uint8(3), 3, 1, 1, 1], 5);
        _expectRuling(F, true, Ruling.Keep, Severity.High);
        assertEq(net.checkerOf(v[0]).stake, 3 * MIN);
        for (uint256 i = 2; i < 5; ++i) {
            assertEq(net.checkerOf(v[i]).stake, MIN * 9 / 10);
        }
    }

    function test_aWhaleCountsOnlyUpToTheCap() public {
        address[] memory v = _weightedVote([uint256(100 * MIN), MIN, MIN, MIN, MIN]);
        _castBy(v, [uint8(3), 1, 1, 1, 1], 5);
        _expectRuling(F, true, Ruling.Lower, Severity.Low);
        (,,,,, uint128 support) = net.voteResult(F);
        assertEq(support, 4 * MIN);
        assertEq(net.voteRound(F).revealedWeight, 7 * MIN);
        assertEq(net.checkerOf(v[0]).stake, 90 * MIN);
    }

    function test_anExactWeightSplitGoesTowardTheClaim() public {
        address[] memory v = _weightedVote([uint256(3 * MIN), MIN, 2 * MIN, 2 * MIN, MIN]);
        _castBy(v, [uint8(3), 3, 1, 1, 1], 4);
        _expectRuling(F, true, Ruling.Lower, Severity.Low);
        for (uint256 i; i < 4; ++i) {
            assertEq(net.checkerOf(v[i]).strikes, 0);
        }
        assertEq(net.checkerOf(v[4]).strikes, 1);
    }

    /// Fixed seeds, so the counts are deterministic: a thin stake is drawn less often, and a whale
    /// no more often than a checker at the cap.
    function test_drawFollowsStakeUpToTheCap() public {
        address thin = _checker("thin", MIN);
        address capped = _checker("capped", 3 * MIN);
        address capped2 = _checker("capped2", 3 * MIN);
        address whale = _checker("whale", 100 * MIN);
        uint256[4] memory seen;
        for (uint256 k; k < 400; ++k) {
            address[] memory drawn = _openRound(keccak256(abi.encode("draw", k)));
            for (uint256 i; i < 3; ++i) {
                if (drawn[i] == thin) ++seen[0];
                if (drawn[i] == capped) ++seen[1];
                if (drawn[i] == capped2) ++seen[2];
                if (drawn[i] == whale) ++seen[3];
            }
        }
        assertEq(seen[0] + seen[1] + seen[2] + seen[3], 1200);
        assertLt(seen[0], 230);
        assertGt(seen[1], 300);
        assertLt(seen[3], 380);
        assertApproxEqAbs(seen[3], seen[1], 50);
        assertApproxEqAbs(seen[3], seen[2], 50);
    }

    /// Three replay checkers first, then five voters with the given stakes, in draw order.
    function _weightedVote(uint256[5] memory stakes) internal returns (address[] memory ordered) {
        _checkers(3);
        _replayed(F);
        address[] memory voters = new address[](5);
        for (uint256 i; i < 5; ++i) {
            voters[i] = _checker(string.concat("voter", vm.toString(i)), stakes[i]);
        }
        address[] memory drawn = _openVote(F, Severity.High, Ruling.Lower, Severity.Low, address(0));
        assertEq(drawn.length, 5);
        ordered = voters;
    }

    function _castBy(address[] memory v, uint8[5] memory options, uint256 speakers) internal {
        _castAll(F, v, options, speakers);
    }

    /// Ballots are random and any checker may stay silent; the result is always the lower median
    /// of the ballots clamped to the claim, and stake only moves from slashed checkers to treasury.
    function testFuzz_outcomeIsTheLowerMedianOfClampedBallots(uint256 seed, uint8 ratedRaw, bool duplicate, uint8 c)
        public
    {
        Severity rated = Severity(bound(ratedRaw, duplicate ? 0 : 1, 3));
        Severity claimed = Severity(bound(c, 0, uint8(rated) == 0 ? 0 : uint8(rated) - 1));
        address[] memory v = _vote(F, rated, duplicate ? Ruling.Duplicate : Ruling.Lower, claimed);
        uint8 floor = duplicate ? 0 : uint8(claimed) + 1;

        (uint8[5] memory options, bool[5] memory spoke, uint256 revealed) = _castRandom(v, seed, rated, floor);
        vm.warp(block.timestamp + 36 minutes);
        net.finalizeVote(F);

        (bool quorum, uint8 outcome, uint256 support) = _expected(options, spoke, revealed);
        _checkResult(rated, floor, quorum, outcome);
        _checkSlashes(v, options, spoke, quorum && support * 2 > revealed, outcome);
    }

    function _castRandom(address[] memory v, uint256 seed, Severity rated, uint8 floor)
        internal
        returns (uint8[5] memory options, bool[5] memory spoke, uint256 revealed)
    {
        for (uint256 i; i < 5; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            (Ruling ruling, Severity s) = (Ruling(r % 3), Severity((r >> 8) % 4));
            _commit(F, v[i], ruling, s);
            spoke[i] = (r >> 16) % 4 != 0;
            uint8 o =
                ruling == Ruling.Duplicate ? 0 : ruling == Ruling.Keep || s >= rated ? uint8(rated) + 1 : uint8(s) + 1;
            options[i] = o < floor ? floor : o;
        }
        for (uint256 i; i < 5; ++i) {
            if (!spoke[i]) continue;
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            _reveal(F, v[i], Ruling(r % 3), Severity((r >> 8) % 4));
            ++revealed;
        }
    }

    function _checkResult(Severity rated, uint8 floor, bool quorum, uint8 outcome) internal view {
        (, bool q, Ruling ruling, Severity severity,,) = net.voteResult(F);
        MockGate.VoteCall memory call = _call(F);
        assertEq(q, quorum);
        assertEq(call.calls, 1);
        assertEq(call.quorum, quorum);
        if (!quorum) return;
        Ruling want = outcome == 0 ? Ruling.Duplicate : outcome > uint8(rated) ? Ruling.Keep : Ruling.Lower;
        assertEq(uint8(ruling), uint8(want));
        assertEq(uint8(call.ruling), uint8(want));
        if (want == Ruling.Lower) assertEq(uint8(severity), outcome - 1);
        assertGe(outcome, floor);
    }

    function _checkSlashes(
        address[] memory v,
        uint8[5] memory options,
        bool[5] memory spoke,
        bool majority,
        uint8 outcome
    ) internal view {
        uint256 slashed;
        for (uint256 i; i < 5; ++i) {
            bool hit = !spoke[i] || (majority && options[i] != outcome);
            assertEq(net.checkerOf(v[i]).stake, hit ? STAKE * 9 / 10 : STAKE);
            assertEq(net.checkerOf(v[i]).openRounds, 0);
            if (hit) slashed += STAKE / 10;
        }
        assertEq(usdg.balanceOf(treasury), slashed);
        assertEq(usdg.balanceOf(address(net)) + slashed, pool.length * STAKE);
    }

    function _expected(uint8[5] memory options, bool[5] memory spoke, uint256 revealed)
        internal
        pure
        returns (bool quorum, uint8 outcome, uint256 support)
    {
        if (revealed < 3) return (false, 0, 0);
        uint8[] memory sorted = new uint8[](revealed);
        uint256 k;
        for (uint256 i; i < 5; ++i) {
            if (spoke[i]) sorted[k++] = options[i];
        }
        for (uint256 i = 1; i < revealed; ++i) {
            for (uint256 j = i; j > 0 && sorted[j - 1] > sorted[j]; --j) {
                (sorted[j - 1], sorted[j]) = (sorted[j], sorted[j - 1]);
            }
        }
        outcome = sorted[(revealed - 1) / 2];
        for (uint256 i; i < revealed; ++i) {
            if (sorted[i] == outcome) ++support;
        }
        return (true, outcome, support);
    }

    /// Opens a vote on a finding whose replay round already ran, with exactly five checkers left.
    function _vote(bytes32 id, Severity rated, Ruling claim, Severity claimed) internal returns (address[] memory v) {
        _checkers(8);
        _replayed(id);
        v = _openVote(id, rated, claim, claimed, address(0));
        assertEq(v.length, 5);
    }

    /// `options` follow the contract's ranking (0 duplicate, 1 + s severity s, rated + 1 keep);
    /// the first `speakers` checkers reveal, the rest stay silent.
    function _castAll(bytes32 id, address[] memory v, uint8[5] memory options, uint256 speakers) internal {
        Severity rated = net.voteRound(id).rated;
        for (uint256 i; i < 5; ++i) {
            (Ruling r, Severity s) = _ballot(options[i], rated);
            _commit(id, v[i], r, s);
        }
        for (uint256 i; i < speakers; ++i) {
            (Ruling r, Severity s) = _ballot(options[i], rated);
            _reveal(id, v[i], r, s);
        }
        vm.warp(block.timestamp + 36 minutes);
        net.finalizeVote(id);
    }

    function _ballot(uint8 option, Severity rated) internal pure returns (Ruling, Severity) {
        if (option == 0) return (Ruling.Duplicate, Severity.Low);
        if (option > uint8(rated)) return (Ruling.Keep, rated);
        return (Ruling.Lower, Severity(option - 1));
    }

    function _expectRuling(bytes32 id, bool quorum, Ruling ruling, Severity severity) internal view {
        MockGate.VoteCall memory call = _call(id);
        assertEq(call.calls, 1);
        assertEq(call.quorum, quorum);
        assertEq(uint8(call.ruling), uint8(ruling));
        assertEq(uint8(call.severity), uint8(severity));
    }

    function _call(bytes32 id) internal view returns (MockGate.VoteCall memory call) {
        (call.calls, call.quorum, call.ruling, call.severity) = gate.voteCalls(id);
    }

    function _replayed(bytes32 id) internal {
        address[] memory drawn = _openRound(id);
        for (uint256 i; i < 3; ++i) {
            replayers.push(drawn[i]);
            bytes32 commitment = net.commitmentOf(id, drawn[i], true, H, _salt(drawn[i]));
            vm.prank(drawn[i]);
            net.commit(id, commitment);
        }
        for (uint256 i; i < 3; ++i) {
            vm.prank(drawn[i]);
            net.reveal(id, true, H, _salt(drawn[i]));
        }
        net.finalize(id);
    }

    function _openVote(bytes32 id, Severity rated, Ruling claim, Severity claimed, address exclude)
        internal
        returns (address[] memory)
    {
        address[] memory list = new address[](exclude == address(0) ? 0 : 1);
        if (exclude != address(0)) list[0] = exclude;
        if (gate.vote(id, rated, claim, claimed, list)) {
            vm.roll(block.number + 1);
            net.drawVote(id);
        }
        return net.voteRound(id).assigned;
    }

    function _openRound(bytes32 id) internal returns (address[] memory) {
        gate.open(id, 3, new address[](0));
        vm.roll(block.number + 1);
        net.draw(id);
        return net.round(id).assigned;
    }

    function _commit(bytes32 id, address c, Ruling ruling, Severity severity) internal {
        bytes32 commitment = net.voteCommitmentOf(id, c, ruling, severity, _salt(c));
        vm.prank(c);
        net.commitVote(id, commitment);
    }

    function _reveal(bytes32 id, address c, Ruling ruling, Severity severity) internal {
        vm.prank(c);
        net.revealVote(id, ruling, severity, _salt(c));
    }

    function _checkers(uint256 n) internal {
        for (uint256 i = pool.length; i < n; ++i) {
            _checker(string.concat("checker", vm.toString(i)), STAKE);
        }
    }

    function _checker(string memory label, uint256 amount) internal returns (address c) {
        c = makeAddr(label);
        _stakeAs(c, amount);
        pool.push(c);
    }

    function _stakeAs(address c, uint256 amount) internal {
        usdg.mint(c, amount);
        vm.startPrank(c);
        usdg.approve(address(net), amount);
        net.stake(amount);
        vm.stopPrank();
    }

    function _salt(address c) internal pure returns (bytes32) {
        return keccak256(abi.encode("salt", c));
    }

    function _in(address[] memory list, address a) internal pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == a) return true;
        }
        return false;
    }
}
