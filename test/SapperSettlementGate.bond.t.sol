// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {ISapperBountyPot, Severity, priceOf} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";
import {MockUSDG} from "./mocks/Mocks.sol";

contract SapperSettlementGateBondTest is Fixture {
    bytes32 constant F = keccak256("finding-1");
    bytes32 constant G = keccak256("finding-2");
    uint128 constant CRIT_BOND = 500e6;
    uint128 constant HIGH_BOND = 200e6;
    uint128 constant MED_BOND = 50e6;

    function setUp() public override {
        super.setUp();
        vm.prank(owner);
        gate.setBondTable(ISapperBountyPot.Table(CRIT_BOND, HIGH_BOND, MED_BOND, 0));
        for (uint256 i; i < 5; ++i) {
            checkers.push(_stake(string.concat("voter", vm.toString(i)), CHECKER_STAKE));
        }
        _fund(client, 10_000e6);
    }

    function test_defaultBondsAreSharesOfSupplyAtDeploy() public {
        MockUSDG sapr = new MockUSDG();
        sapr.mint(address(this), 1_000_000_000e6);
        SapperCheckerNet net2 = new SapperCheckerNet(address(sapr), treasury, MIN_STAKE, owner);
        SapperSettlementGate gate2 = new SapperSettlementGate(
            address(scope), address(pot), address(net2), address(validation), keeper, guardian, resolver, owner
        );
        assertEq(address(gate2.bondToken()), address(sapr));
        ISapperBountyPot.Table memory t = gate2.bondTable();
        assertEq(t.crit, 500_000e6);
        assertEq(t.high, 200_000e6);
        assertEq(t.med, 50_000e6);
        assertEq(t.low, 0);
    }

    function test_aClaimNeedsTheBreakersOwnBond() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.NoBond.selector, F, breaker));
        gate.claim(F, target, chain, 1, 0, breaker, agentId, 0);
        _drawRound(F);

        address stranger = makeAddr("stranger");
        usdg.mint(stranger, CRIT_BOND);
        vm.startPrank(stranger);
        usdg.approve(address(gate), CRIT_BOND);
        gate.postBond(F, Severity.Critical);
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.NoBond.selector, F, breaker));
        gate.claim(F, target, chain, 1, 0, breaker, agentId, 0);
        _drawRound(F);

        _postBond(F, Severity.High);
        _claim(F);
        assertEq(uint8(gate.bondOf(F, breaker).status), uint8(SapperSettlementGate.BondStatus.Held));
        assertEq(pot.lockOf(F).amount, 2_500e6);
        assertEq(pot.unlockedBalance(client), 7_500e6);

        vm.prank(stranger);
        gate.cancelBond(F);
        assertEq(gate.bondCredit(stranger), CRIT_BOND);
        vm.prank(stranger);
        gate.withdrawBondCredit(CRIT_BOND);
        assertEq(usdg.balanceOf(stranger), CRIT_BOND);
        vm.prank(breaker);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.BondNotPosted.selector, F));
        gate.cancelBond(F);
    }

    function test_postBondGuards() public {
        vm.startPrank(breaker);
        vm.expectRevert(SapperSettlementGate.ZeroFinding.selector);
        gate.postBond(bytes32(0), Severity.Low);
        vm.expectRevert();
        gate.postBond(F, Severity.Critical);
        gate.postBond(F, Severity.Low);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.BondExists.selector, F, breaker));
        gate.postBond(F, Severity.Low);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.InsufficientBondCredit.selector, 0, 1));
        gate.withdrawBondCredit(1);
        vm.stopPrank();
        _claim(F);
        vm.prank(fixer);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.FindingExists.selector, F));
        gate.postBond(F, Severity.Low);
    }

    function test_theBondReturnsInFullOnSettlement() public {
        _confirm(F);
        assertEq(gate.heldBonds(), CRIT_BOND);
        assertEq(usdg.balanceOf(address(gate)), CRIT_BOND);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        vm.warp(block.timestamp + 72 hours);
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.BondReturned(F, breaker, CRIT_BOND);
        pot.settle(F);
        assertEq(gate.bondCredit(breaker), CRIT_BOND);
        assertEq(gate.heldBonds(), 0);
        vm.prank(breaker);
        gate.withdrawBondCredit(CRIT_BOND);
        assertEq(usdg.balanceOf(breaker), CRIT_BOND);
        assertEq(usdg.balanceOf(address(gate)), 0);
    }

    function test_aFailedReplaySlashesTheBond() public {
        address[] memory assigned = _claim(F);
        for (uint256 i; i < assigned.length; ++i) {
            _commit(F, assigned[i], false, bytes32(0));
        }
        for (uint256 i; i < assigned.length; ++i) {
            _reveal(F, assigned[i], false, bytes32(0));
        }
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.BondSlashed(F, breaker, CRIT_BOND, 0);
        net.finalize(F);
        assertEq(gate.slashedBonds(), CRIT_BOND);
        assertEq(gate.bondCredit(breaker), 0);
        assertEq(pot.unlockedBalance(client), 10_000e6);

        uint256 before = usdg.balanceOf(treasury);
        assertEq(gate.collectSlashedBonds(), CRIT_BOND);
        assertEq(usdg.balanceOf(treasury) - before, CRIT_BOND);
        assertEq(gate.slashedBonds(), 0);
    }

    function test_aRoundWithoutAMajorityReturnsTheBond() public {
        _claim(F);
        vm.warp(block.timestamp + 36 minutes);
        net.finalize(F);
        assertEq(uint8(_status(F)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(gate.bondCredit(breaker), CRIT_BOND);
        assertEq(gate.slashedBonds(), 0);
    }

    function test_aDuplicateAtRatingSlashesTheBond() public {
        _fund(client, 10_000e6);
        _confirm(F);
        _rate(F, Severity.High, ROOT_CAUSE);
        _confirm(G);
        _rate(G, Severity.High, ROOT_CAUSE);
        assertEq(uint8(_status(G)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(gate.slashedBonds(), CRIT_BOND + CRIT_BOND - HIGH_BOND);
        assertEq(gate.bondOf(G, breaker).amount, 0);
        assertEq(gate.heldBonds(), HIGH_BOND);
    }

    function test_aLowerRatingSlashesTheTierDifference() public {
        _confirm(F);
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.BondSlashed(F, breaker, CRIT_BOND - HIGH_BOND, HIGH_BOND);
        _rate(F, Severity.High, ROOT_CAUSE);
        assertEq(gate.slashedBonds(), CRIT_BOND - HIGH_BOND);
        assertEq(gate.bondOf(F, breaker).amount, HIGH_BOND);
        assertEq(uint8(gate.bondOf(F, breaker).severity), uint8(Severity.High));
        vm.warp(block.timestamp + 72 hours);
        pot.settle(F);
        assertEq(gate.bondCredit(breaker), HIGH_BOND);
    }

    function test_aRatingAboveTheClaimIsCappedAtTheClaim() public {
        _postBond(F, Severity.High);
        _confirm(F);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        assertEq(uint8(gate.finding(F).severity), uint8(Severity.High));
        assertEq(pot.lockOf(F).amount, 2_500e6);
        assertEq(gate.slashedBonds(), 0);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(F);
        assertEq(pot.earningsOf(breaker), 2_500e6 * 8 / 10 * 7 / 10);
        assertEq(gate.bondCredit(breaker), HIGH_BOND);
    }

    function test_aVoteThatLowersTheSeveritySlashesTheDifference() public {
        _confirm(F);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        _dispute(F, Severity.Medium, 0);
        _voteAll(F, Ruling.Lower, Severity.High);
        assertEq(gate.slashedBonds(), CRIT_BOND - HIGH_BOND);
        pot.settle(F);
        assertEq(gate.bondCredit(breaker), HIGH_BOND);
        assertEq(gate.heldBonds(), 0);
    }

    function test_aDuplicateVoteSlashesWhatRemains() public {
        _confirm(F);
        _rate(F, Severity.High, ROOT_CAUSE);
        _dispute(F, Severity.Low, keccak256("known"));
        _voteAll(F, Ruling.Duplicate, Severity.Low);
        assertEq(gate.slashedBonds(), CRIT_BOND);
        assertEq(gate.bondCredit(breaker), 0);
        assertEq(uint8(gate.bondOf(F, breaker).status), uint8(SapperSettlementGate.BondStatus.Closed));
    }

    function test_theResolverFallbackSlashesLikeAVote() public {
        _confirm(F);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        _dispute(F, Severity.Medium, 0);
        vm.warp(block.timestamp + 36 minutes);
        net.finalizeVote(F);
        vm.prank(resolver);
        gate.resolve(F, Severity.Medium, false);
        assertEq(gate.slashedBonds(), CRIT_BOND - MED_BOND);
        assertEq(gate.bondOf(F, breaker).amount, MED_BOND);
    }

    function test_anUnratedClaimReturnsItsBondAtTheRefund() public {
        _confirm(F);
        vm.warp(pot.lockOf(F).expiry + 1);
        vm.prank(makeAddr("anyone"));
        pot.reclaimExpired(F);
        assertEq(pot.unlockedBalance(client), 10_000e6);
        assertEq(gate.bondCredit(breaker), CRIT_BOND);
        assertEq(gate.heldBonds(), 0);
    }

    function test_releaseBondCoversARefundTheGateMissed() public {
        _confirm(F);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.BondNotRefunded.selector, F));
        gate.releaseBond(F);
        vm.warp(pot.lockOf(F).expiry + 1);
        vm.mockCallRevert(address(gate), abi.encodeCall(gate.onExpired, (F)), "down");
        pot.reclaimExpired(F);
        vm.clearMockedCalls();
        assertEq(pot.unlockedBalance(client), 10_000e6);
        assertEq(uint8(gate.bondOf(F, breaker).status), uint8(SapperSettlementGate.BondStatus.Held));

        gate.releaseBond(F);
        assertEq(gate.bondCredit(breaker), CRIT_BOND);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.BondNotPosted.selector, F));
        gate.releaseBond(F);
    }

    function test_aTableChangeNeverMovesAPostedBond() public {
        _confirm(F);
        vm.prank(owner);
        gate.setBondTable(ISapperBountyPot.Table(900e6, 10e6, 10e6, 0));
        _rate(F, Severity.High, ROOT_CAUSE);
        assertEq(gate.bondOf(F, breaker).amount, HIGH_BOND);
        assertEq(gate.slashedBonds(), CRIT_BOND - HIGH_BOND);
        assertEq(gate.bondFor(Severity.Critical), 900e6);
    }

    function test_bondTableConfig() public {
        vm.startPrank(owner);
        vm.expectRevert(SapperSettlementGate.BadConfig.selector);
        gate.setBondTable(ISapperBountyPot.Table(1, 2, 0, 0));
        vm.expectRevert(SapperSettlementGate.BadConfig.selector);
        gate.setBondTable(ISapperBountyPot.Table(3, 2, 1, 2));
        vm.expectEmit(address(gate));
        emit SapperSettlementGate.BondTableSet(3, 2, 1, 1);
        gate.setBondTable(ISapperBountyPot.Table(3, 2, 1, 1));
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert();
        gate.setBondTable(ISapperBountyPot.Table(0, 0, 0, 0));
    }

    /// Every path a finding can take. Whatever happens, each bond ends either returned or slashed
    /// and the two add up to what was posted, exactly.
    function testFuzz_bondedEqualsReturnedPlusSlashed(
        uint128 crit,
        uint128 high,
        uint128 med,
        uint128 low,
        uint8 claimed,
        uint8 rated,
        uint8 voted,
        uint8 path
    ) public {
        crit = uint128(bound(crit, 0, 1e30));
        high = uint128(bound(high, 0, crit));
        med = uint128(bound(med, 0, high));
        low = uint128(bound(low, 0, med));
        vm.prank(owner);
        gate.setBondTable(ISapperBountyPot.Table(crit, high, med, low));
        Severity c = Severity(bound(claimed, 0, 3));
        uint256 posted = priceOf(ISapperBountyPot.Table(crit, high, med, low), c);
        _postBond(F, c);
        _claim(F);

        posted += _walk(Severity(bound(rated, 0, 3)), voted, path % 9);

        assertEq(gate.heldBonds(), 0);
        assertEq(gate.bondOf(F, breaker).amount, 0);
        assertEq(gate.bondCredit(breaker) + gate.slashedBonds(), posted);
        assertEq(usdg.balanceOf(address(gate)), posted);
        assertEq(usdg.balanceOf(address(pot)), pot.unlockedBalance(client) + pot.lockedBalance(client) + _earned());

        uint256 credit = gate.bondCredit(breaker);
        vm.prank(breaker);
        gate.withdrawBondCredit(credit);
        uint256 slashed = gate.collectSlashedBonds();
        assertEq(usdg.balanceOf(breaker) + slashed, posted);
        assertEq(usdg.balanceOf(address(gate)), 0);
    }

    /// Bonds stay outstanding on several open claims while the client withdraws and reclaims.
    function testFuzz_refundsIgnoreOutstandingBonds(uint96 funded, uint8 open, uint96 request) public {
        funded = uint96(bound(funded, 1, 1e14));
        _fund(client, funded);
        open = uint8(bound(open, 1, 3));
        for (uint256 i; i < open; ++i) {
            bytes32 id = keccak256(abi.encode("open", i));
            _postBond(id, Severity(3 - i));
            _claim(id);
        }
        uint256 held = gate.heldBonds();
        uint256 unlocked = pot.unlockedBalance(client);
        request = uint96(bound(request, 0, unlocked));
        vm.prank(client);
        pot.withdraw(request);
        vm.warp(block.timestamp + gate.ratingWindow() + 1);
        for (uint256 i; i < open; ++i) {
            pot.reclaimExpired(keccak256(abi.encode("open", i)));
        }
        uint256 all = pot.unlockedBalance(client);
        vm.prank(client);
        pot.withdraw(all);
        assertEq(usdg.balanceOf(client), uint256(10_000e6) + funded);
        assertEq(pot.lockedBalance(client), 0);
        assertEq(gate.bondCredit(breaker), held);
        assertEq(usdg.balanceOf(address(gate)), held);
    }

    /// Returns any bond posted on the way besides F's own.
    function _walk(Severity r, uint8 voted, uint8 path) internal returns (uint256 extra) {
        if (path == 0) {
            _replay(F, false, bytes32(0));
            return 0;
        }
        if (path == 1) {
            vm.warp(block.timestamp + 36 minutes);
            net.finalize(F);
            return 0;
        }
        _replay(F, true, RESULT);
        if (path == 2) {
            vm.warp(pot.lockOf(F).expiry + 1);
            pot.reclaimExpired(F);
            return 0;
        }
        if (path == 3) {
            extra = gate.bondFor(Severity.Critical);
            _confirm(G);
            _rate(G, Severity.Low, ROOT_CAUSE);
            _rate(F, r, ROOT_CAUSE);
            vm.warp(block.timestamp + 72 hours);
            pot.settle(G);
            return extra;
        }
        _rate(F, r, ROOT_CAUSE);
        Severity rated = gate.finding(F).severity;
        if (path == 4 || (rated == Severity.Low && path < 8)) {
            vm.warp(block.timestamp + 72 hours);
            pot.settle(F);
            return 0;
        }
        if (path == 8) {
            _dispute(F, Severity.Low, keccak256("known"));
            vm.warp(pot.lockOf(F).expiry + 1);
            pot.reclaimExpired(F);
            return 0;
        }
        Severity lower = Severity(bound(voted, 0, uint8(rated) - 1));
        _dispute(F, lower, path == 7 ? keccak256("known") : bytes32(0));
        Ruling ruling = path == 5 ? Ruling.Lower : path == 6 ? Ruling.Keep : Ruling.Duplicate;
        _voteAll(F, ruling, lower);
        if (ruling != Ruling.Duplicate) pot.settle(F);
    }

    function _earned() internal view returns (uint256 total) {
        total =
            pot.earningsOf(breaker) + pot.earningsOf(fixer) + pot.earningsOf(treasury) + pot.earningsOf(address(burn));
        for (uint256 i; i < checkers.length; ++i) {
            total += pot.earningsOf(checkers[i]);
        }
    }

    function _dispute(bytes32 id, Severity severity, bytes32 duplicateOf) internal {
        vm.prank(client);
        gate.dispute(id, severity, duplicateOf, EVIDENCE);
        _drawVote(id);
    }

    function _voteAll(bytes32 id, Ruling ruling, Severity severity) internal {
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
        net.finalizeVote(id);
    }
}
