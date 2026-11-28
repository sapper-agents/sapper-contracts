// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Fixture} from "./Fixture.sol";
import {SapperFixBond} from "../src/SapperFixBond.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {OwnedTarget} from "./mocks/Mocks.sol";
import {MockSapr, TaxedToken} from "./mocks/FixBondMocks.sol";

contract SapperFixBondTest is Fixture {
    MockSapr sapr;
    SapperFixBond bond;

    uint256 constant BOND = 5_000_000e18;
    uint32 constant D24 = 24 hours;
    uint32 constant D72 = 72 hours;
    uint32 constant D7 = 7 days;
    bytes32 constant F = keccak256("finding-1");
    bytes32 constant G = keccak256("finding-2");

    function setUp() public override {
        super.setUp();
        sapr = new MockSapr();
        bond = new SapperFixBond(address(sapr), address(gate), keeper, treasury, owner);
        _fund(client, 1_000_000e6);
    }

    function _bond(address who, uint256 amount, uint32 deadline) internal {
        sapr.mint(who, amount);
        vm.startPrank(who);
        sapr.approve(address(bond), amount);
        bond.bond(amount, deadline);
        vm.stopPrank();
    }

    function _rated(bytes32 id, Severity severity) internal returns (uint64 disclosedAt) {
        _confirm(id);
        _rate(id, severity, keccak256(abi.encode("cause", id)));
        disclosedAt = uint64(block.timestamp);
    }

    function _settled(bytes32 id, Severity severity) internal returns (uint64 disclosedAt) {
        disclosedAt = _rated(id, severity);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(id);
    }

    function _record(bytes32 id, uint64 disclosedAt, uint64 fixedAt) internal {
        if (block.timestamp < fixedAt) vm.warp(fixedAt);
        vm.prank(keeper);
        bond.recordFix(id, disclosedAt, fixedAt);
    }

    function test_promiseIsPublicFromTheMomentItIsMade() public {
        sapr.mint(client, BOND);
        vm.startPrank(client);
        sapr.approve(address(bond), BOND);
        vm.expectEmit(address(bond));
        emit SapperFixBond.Bonded(client, BOND, D72, uint64(block.timestamp));
        bond.bond(BOND, D72);
        vm.stopPrank();

        SapperFixBond.Bond memory b = bond.bondOf(client);
        assertEq(b.amount, BOND);
        assertEq(b.deadline, D72);
        assertEq(b.since, block.timestamp);
        assertEq(b.exitRequestedAt, 0);
        assertEq(bond.exitAt(client), 0);
        assertEq(bond.totalBonded(), BOND);
        assertEq(sapr.balanceOf(address(bond)), BOND);
        assertEq(bond.deadlineFor(D72, Severity.Critical), 72 hours);
        assertEq(bond.deadlineFor(D72, Severity.High), 144 hours);
        assertEq(bond.deadlineFor(D72, Severity.Medium), 288 hours);
    }

    function test_deadlineComesFromThePresets() public {
        sapr.mint(client, BOND);
        vm.startPrank(client);
        sapr.approve(address(bond), BOND);
        uint32[5] memory bad = [uint32(0), 1 hours, 48 hours, 7 days + 1, 30 days];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(SapperFixBond.BadDeadline.selector, bad[i]));
            bond.bond(BOND, bad[i]);
        }
        vm.expectRevert(SapperFixBond.BadAmount.selector);
        bond.bond(0, D24);
        vm.stopPrank();

        uint32[3] memory presets = [D24, D72, D7];
        for (uint256 i; i < presets.length; ++i) {
            address who = makeAddr(string.concat("preset", vm.toString(i)));
            _bond(who, BOND, presets[i]);
            assertEq(bond.bondOf(who).deadline, presets[i]);
        }
    }

    function test_oneBondPerClientAndTopUps() public {
        _bond(client, BOND, D72);
        sapr.mint(client, BOND);
        vm.startPrank(client);
        sapr.approve(address(bond), BOND);
        vm.expectRevert(SapperFixBond.BondExists.selector);
        bond.bond(BOND, D24);

        uint64 since = bond.bondOf(client).since;
        vm.warp(block.timestamp + 5 days);
        vm.expectEmit(address(bond));
        emit SapperFixBond.BondAdded(client, 1e18, BOND + 1e18);
        bond.add(1e18);
        vm.stopPrank();
        assertEq(bond.bondOf(client).amount, BOND + 1e18);
        assertEq(bond.bondOf(client).since, since);
        assertEq(bond.bondOf(client).deadline, D72);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoBond.selector, makeAddr("stranger")));
        bond.add(1);
    }

    function test_creditsWhatArrived() public {
        TaxedToken taxed = new TaxedToken();
        SapperFixBond taxedBond = new SapperFixBond(address(taxed), address(gate), keeper, treasury, owner);
        taxed.mint(client, 100e18);
        vm.startPrank(client);
        taxed.approve(address(taxedBond), 100e18);
        taxedBond.bond(100e18, D24);
        vm.stopPrank();
        assertEq(taxedBond.bondOf(client).amount, 90e18);
        assertEq(taxed.balanceOf(address(taxedBond)), taxedBond.totalBonded());
    }

    function test_fixInsideTheDeadlineChangesNothing() public {
        _bond(client, BOND, D72);
        uint64 t = _settled(F, Severity.Critical);

        vm.expectEmit(address(bond));
        emit SapperFixBond.PromiseKept(client, F, t, t + 72 hours, 72 hours);
        _record(F, t, t + 72 hours);

        assertEq(uint8(bond.outcomeOf(F)), uint8(SapperFixBond.Outcome.Kept));
        (uint32 kept, uint32 missed) = bond.recordOf(client);
        assertEq(kept, 1);
        assertEq(missed, 0);
        assertEq(bond.bondOf(client).amount, BOND);
        assertEq(sapr.balanceOf(treasury), 0);
        assertEq(sapr.balanceOf(address(bond)), BOND);
    }

    function test_highGetsTwiceTheDeadlineAndMediumFourTimes() public {
        _bond(client, BOND, D24);
        uint64 high = _settled(F, Severity.High);
        uint64 medium = _settled(G, Severity.Medium);
        bytes32 late = keccak256("finding-3");
        uint64 lateAt = _settled(late, Severity.High);

        _record(F, high, high + 48 hours);
        _record(G, medium, medium + 96 hours);
        assertEq(uint8(bond.outcomeOf(F)), uint8(SapperFixBond.Outcome.Kept));
        assertEq(uint8(bond.outcomeOf(G)), uint8(SapperFixBond.Outcome.Kept));
        assertEq(sapr.balanceOf(treasury), 0);

        vm.expectEmit(address(bond));
        emit SapperFixBond.PromiseMissed(client, late, lateAt, lateAt + 48 hours + 1, 48 hours, BOND / 10);
        _record(late, lateAt, lateAt + 48 hours + 1);
        assertEq(sapr.balanceOf(treasury), BOND / 10);
    }

    function test_lowFindingsCarryNoPromise() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Low);
        vm.warp(t + 60 days);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoPromise.selector, Severity.Low));
        bond.recordFix(F, t, t + 30 days);
        assertEq(bond.bondOf(client).amount, BOND);
    }

    function test_missForfeitsTenPercentPerDeadlineElapsed() public {
        uint256[6] memory elapsed =
            [uint256(24 hours + 1), 48 hours - 1, 48 hours, 72 hours, 96 hours + 5, 120 hours - 1];
        uint256[6] memory bps = [uint256(1_000), 1_000, 2_000, 3_000, 4_000, 4_000];
        for (uint256 i; i < elapsed.length; ++i) {
            address who = makeAddr(string.concat("client", vm.toString(i)));
            address on = address(new OwnedTarget(who));
            vm.prank(who);
            scope.optIn(on, chain, ROOT, disclosure, "");
            _bond(who, BOND, D24);

            bytes32 id = keccak256(abi.encode("miss", i));
            _claimTier(id, on, 0);
            _replay(id, true, RESULT);
            _rate(id, Severity.Critical, keccak256(abi.encode("cause", id)));
            uint64 t = uint64(block.timestamp);
            vm.warp(t + 72 hours);
            pot.settle(id);

            uint256 before = sapr.balanceOf(treasury);
            _record(id, t, t + uint64(elapsed[i]));
            uint256 expected = BOND * bps[i] / 10_000;
            assertEq(sapr.balanceOf(treasury) - before, expected, vm.toString(i));
            assertEq(bond.bondOf(who).amount, BOND - expected);
            assertEq(uint8(bond.outcomeOf(id)), uint8(SapperFixBond.Outcome.Missed));
        }
    }

    function test_forfeitIsCappedAtHalfPerFinding() public {
        _bond(client, BOND, D24);
        uint64 first = _settled(F, Severity.Critical);
        uint64 second = _settled(G, Severity.Critical);

        _record(F, first, first + 120 hours);
        assertEq(sapr.balanceOf(treasury), BOND / 2);

        vm.warp(second + 400 days);
        _record(G, second, second + 400 days);
        assertEq(sapr.balanceOf(treasury), BOND / 2 + BOND / 4);
        assertEq(bond.bondOf(client).amount, BOND / 4);
        assertEq(sapr.balanceOf(address(bond)), bond.totalBonded());
        (uint32 kept, uint32 missed) = bond.recordOf(client);
        assertEq(kept, 0);
        assertEq(missed, 2);
    }

    function test_onlyTheVerifierPostsResults() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Critical);
        vm.warp(t + 10 days);

        address[4] memory others = [owner, client, treasury, makeAddr("stranger")];
        for (uint256 i; i < others.length; ++i) {
            vm.startPrank(others[i]);
            vm.expectRevert(SapperFixBond.NotVerifier.selector);
            bond.recordFix(F, t, t + 10 days);
            vm.expectRevert(SapperFixBond.NotVerifier.selector);
            bond.settleExit(client, new bytes32[](0), new uint64[](0));
            vm.stopPrank();
        }
        assertEq(bond.bondOf(client).amount, BOND);
    }

    function test_ownerSetsVerifierAndTreasuryAndNothingElse() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Critical);
        address next = makeAddr("nextVerifier");
        address vault = makeAddr("nextTreasury");

        vm.startPrank(client);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, client));
        bond.setVerifier(client);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, client));
        bond.setTreasury(client);
        vm.stopPrank();

        vm.startPrank(owner);
        vm.expectRevert(SapperFixBond.ZeroAddress.selector);
        bond.setVerifier(address(0));
        vm.expectRevert(SapperFixBond.ZeroAddress.selector);
        bond.setTreasury(address(0));
        vm.expectRevert(SapperFixBond.NoRenounce.selector);
        bond.renounceOwnership();
        bond.setVerifier(next);
        bond.setTreasury(vault);
        vm.stopPrank();

        vm.warp(t + 49 hours);
        vm.prank(keeper);
        vm.expectRevert(SapperFixBond.NotVerifier.selector);
        bond.recordFix(F, t, t + 49 hours);
        vm.prank(next);
        bond.recordFix(F, t, t + 49 hours);
        assertEq(sapr.balanceOf(vault), BOND / 5);
        assertEq(sapr.balanceOf(treasury), 0);
    }

    function test_verifierCannotCiteWhatTheGateHasNotClosed() public {
        _bond(client, BOND, D24);
        uint64 t = uint64(block.timestamp);
        bytes32 unknown = keccak256("never claimed");
        bytes32 claimed = keccak256("claimed");
        bytes32 confirmed = keccak256("confirmed");
        bytes32 failed = keccak256("failed replay");
        bytes32 duplicate = keccak256("duplicate");
        bytes32 disputed = keccak256("disputed");
        bytes32 thrownOut = keccak256("thrown out");
        bytes32 unrated = keccak256("unrated");

        _claim(claimed);
        _confirm(confirmed);
        _claim(failed);
        _replay(failed, false, bytes32(0));
        _rated(F, Severity.Critical);
        _confirm(duplicate);
        _rate(duplicate, Severity.Critical, keccak256(abi.encode("cause", F)));
        // With only the three Checkers that replayed it staked, a dispute waits for the resolver.
        _rated(disputed, Severity.Critical);
        vm.prank(client);
        gate.dispute(disputed, Severity.Low, 0, EVIDENCE);
        assertEq(uint8(gate.disputeOf(disputed).stage), uint8(SapperSettlementGate.DisputeStage.Fallback));
        _rated(thrownOut, Severity.Critical);
        vm.prank(client);
        gate.dispute(thrownOut, Severity.Low, 0, EVIDENCE);
        vm.prank(resolver);
        gate.resolve(thrownOut, Severity.Low, true);
        // With three more staked, the next dispute goes to a Checker vote.
        for (uint256 i; i < 3; ++i) {
            _stake(string.concat("voter", vm.toString(i)), CHECKER_STAKE);
        }
        bytes32 inVote = keccak256("in a vote");
        _rated(inVote, Severity.Critical);
        vm.prank(client);
        gate.dispute(inVote, Severity.Low, 0, EVIDENCE);
        assertEq(uint8(gate.disputeOf(inVote).stage), uint8(SapperSettlementGate.DisputeStage.Voting));
        _confirm(unrated);

        bytes32[9] memory ids = [unknown, claimed, confirmed, failed, F, duplicate, disputed, thrownOut, inVote];
        vm.warp(t + 71 hours);
        for (uint256 i; i < ids.length; ++i) {
            vm.prank(keeper);
            vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotOnRecord.selector, ids[i]));
            bond.recordFix(ids[i], t, t + 60 hours);
        }

        vm.warp(pot.lockOf(unrated).expiry + 1);
        pot.reclaimExpired(unrated);
        assertEq(uint8(_status(unrated)), uint8(SapperSettlementGate.Status.Expired));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotOnRecord.selector, unrated));
        bond.recordFix(unrated, t, t + 60 hours);

        assertEq(bond.bondOf(client).amount, BOND);
        assertEq(sapr.balanceOf(treasury), 0);
    }

    function test_citesFindingsPaidUnpaidOrExpiredAfterRating() public {
        _bond(client, BOND, D7);
        uint64 paid = _settled(F, Severity.Critical);
        _record(F, paid, paid + 1 days);

        // No pot behind this client: the finding is confirmed and rated but never paid.
        address broke = makeAddr("unfunded");
        address on = address(new OwnedTarget(broke));
        vm.prank(broke);
        scope.optIn(on, chain, ROOT, disclosure, "");
        _bond(broke, BOND, D24);
        _claimTier(G, on, 0);
        _replay(G, true, RESULT);
        _rate(G, Severity.Critical, keccak256("unpaid cause"));
        uint64 unpaid = uint64(block.timestamp);
        assertEq(pot.lockOf(G).amount, 0);

        vm.warp(unpaid + 72 hours - 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotOnRecord.selector, G));
        bond.recordFix(G, unpaid, unpaid + 30 hours);
        vm.warp(unpaid + 72 hours);
        _record(G, unpaid, unpaid + 30 hours);
        assertEq(sapr.balanceOf(treasury), BOND / 10);

        bytes32 expired = keccak256("expired after rating");
        uint64 t = _rated(expired, Severity.Critical);
        vm.warp(pot.lockOf(expired).expiry + 1);
        pot.reclaimExpired(expired);
        assertEq(uint8(_status(expired)), uint8(SapperSettlementGate.Status.Expired));
        _record(expired, t, t + 6 days);
        assertEq(uint8(bond.outcomeOf(expired)), uint8(SapperFixBond.Outcome.Kept));
    }

    function test_clientWithoutBondHasNothingToForfeit() public {
        uint64 t = _settled(F, Severity.Critical);
        vm.warp(t + 30 days);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoBond.selector, client));
        bond.recordFix(F, t, t + 30 days);
    }

    function test_promiseCoversFindingsDisclosedWhileItStands() public {
        uint64 early = _settled(F, Severity.Critical);
        _bond(client, BOND, D24);
        uint64 covered = _settled(G, Severity.Critical);

        vm.prank(client);
        bond.requestExit();
        uint64 notice = uint64(block.timestamp);
        bytes32 inTail = keccak256("first week of the notice");
        bytes32 afterTail = keccak256("second week of the notice");
        vm.warp(notice + 7 days - 73 hours);
        uint64 tail = _settled(inTail, Severity.Critical);
        vm.warp(notice + 7 days);
        uint64 late = _rated(afterTail, Severity.Critical);
        vm.warp(late + 72 hours);
        pot.settle(afterTail);

        vm.startPrank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotCovered.selector, F));
        bond.recordFix(F, early, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotCovered.selector, afterTail));
        bond.recordFix(afterTail, late, uint64(block.timestamp));
        bond.recordFix(G, covered, covered + 1 hours);
        bond.recordFix(inTail, tail, tail + 1 hours);
        vm.stopPrank();
        assertEq(bond.bondOf(client).amount, BOND);
        (uint32 kept,) = bond.recordOf(client);
        assertEq(kept, 2);
    }

    /// A claim is visible on chain before its finding is disclosed. Giving notice at that moment
    /// does not take the finding out of the promise.
    function test_noticeGivenWhenAClaimAppearsDoesNotEscapeIt() public {
        _bond(client, BOND, D24);
        _claim(F);
        vm.prank(client);
        bond.requestExit();

        _replay(F, true, RESULT);
        vm.warp(block.timestamp + 40 minutes);
        _rate(F, Severity.Critical, keccak256("cause"));
        uint64 t = uint64(block.timestamp);
        vm.warp(t + 72 hours);
        pot.settle(F);

        vm.warp(bond.exitAt(client));
        bytes32[] memory open = new bytes32[](1);
        uint64[] memory times = new uint64[](1);
        open[0] = F;
        times[0] = t;
        vm.prank(keeper);
        bond.settleExit(client, open, times);
        assertEq(sapr.balanceOf(treasury), BOND / 2);
        assertEq(sapr.balanceOf(client), BOND / 2);
    }

    function test_timesMustBeOrderedAndPast() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Critical);
        vm.startPrank(keeper);
        vm.expectRevert(SapperFixBond.BadTimes.selector);
        bond.recordFix(F, t, t - 1);
        vm.expectRevert(SapperFixBond.BadTimes.selector);
        bond.recordFix(F, t, uint64(block.timestamp) + 1);
        vm.stopPrank();
    }

    function test_eachFindingIsRecordedOnce() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Critical);
        _record(F, t, t + 100 hours);
        uint256 left = bond.bondOf(client).amount;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.AlreadyRecorded.selector, F));
        bond.recordFix(F, t, t + 100 hours);
        assertEq(bond.bondOf(client).amount, left);
    }

    function test_nothingIsForfeitedWhileAFindingIsUnresolved() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Critical);
        address stranger = makeAddr("stranger");

        // Far past every deadline, with the fix still unproven: no call by anyone moves the bond.
        for (uint256 day = 1; day <= 60; day += 7) {
            vm.warp(t + day * 1 days);
            address[4] memory callers = [owner, client, treasury, stranger];
            for (uint256 i; i < callers.length; ++i) {
                vm.startPrank(callers[i]);
                vm.expectRevert(SapperFixBond.NotVerifier.selector);
                bond.recordFix(F, t, uint64(block.timestamp));
                vm.expectRevert();
                bond.withdraw();
                vm.stopPrank();
            }
            assertEq(bond.bondOf(client).amount, BOND);
            assertEq(sapr.balanceOf(treasury), 0);
            assertEq(uint8(bond.outcomeOf(F)), uint8(SapperFixBond.Outcome.None));
            assertEq(bond.exitAt(client), 0);
        }

        vm.expectEmit(address(bond));
        emit SapperFixBond.PromiseMissed(client, F, t, uint64(block.timestamp), 24 hours, BOND / 2);
        _record(F, t, uint64(block.timestamp));
        assertEq(sapr.balanceOf(treasury), BOND / 2);
    }

    function test_exitTakesFourteenDaysForEveryone() public {
        address calm = makeAddr("calm");
        _bond(calm, BOND, D24);
        _bond(client, BOND, D24);
        _settled(F, Severity.Critical);

        uint64 requested = uint64(block.timestamp);
        vm.expectEmit(address(bond));
        emit SapperFixBond.ExitRequested(calm, requested + 14 days);
        vm.prank(calm);
        bond.requestExit();
        vm.expectEmit(address(bond));
        emit SapperFixBond.ExitRequested(client, requested + 14 days);
        vm.prank(client);
        bond.requestExit();
        assertEq(bond.exitAt(calm), bond.exitAt(client));

        vm.startPrank(client);
        vm.expectRevert(SapperFixBond.ExitPending.selector);
        bond.requestExit();
        vm.expectRevert(SapperFixBond.ExitPending.selector);
        bond.add(1);
        vm.expectRevert(SapperFixBond.BondExists.selector);
        bond.bond(1, D24);
        vm.stopPrank();

        bytes32[] memory none = new bytes32[](0);
        uint64[] memory noTimes = new uint64[](0);
        vm.warp(requested + 14 days - 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoticeRunning.selector, requested + 14 days));
        bond.settleExit(calm, none, noTimes);

        vm.warp(requested + 14 days);
        vm.expectEmit(address(bond));
        emit SapperFixBond.Exited(calm, BOND, 0);
        vm.prank(keeper);
        bond.settleExit(calm, none, noTimes);
        assertEq(sapr.balanceOf(calm), BOND);
        assertEq(bond.bondOf(calm).amount, 0);
        assertEq(bond.exitAt(calm), 0);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoBond.selector, calm));
        bond.settleExit(calm, none, noTimes);
    }

    function test_settleExitNeedsAnExit() public {
        _bond(client, BOND, D24);
        vm.prank(keeper);
        vm.expectRevert(SapperFixBond.NoExitPending.selector);
        bond.settleExit(client, new bytes32[](0), new uint64[](0));
        vm.prank(client);
        vm.expectRevert(SapperFixBond.NoExitPending.selector);
        bond.withdraw();
    }

    function test_clientLeavesAloneWhenTheVerifierIsGone() public {
        _bond(client, BOND, D24);
        vm.prank(client);
        bond.requestExit();
        uint64 ready = bond.exitAt(client) + 3 days;

        vm.warp(ready - 1);
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoticeRunning.selector, ready));
        bond.withdraw();

        vm.warp(ready);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NoBond.selector, makeAddr("stranger")));
        bond.withdraw();
        vm.prank(client);
        bond.withdraw();
        assertEq(sapr.balanceOf(client), BOND);
        assertEq(bond.totalBonded(), 0);
    }

    function test_exitChargesFindingsLeftOpen() public {
        _bond(client, BOND, D72);
        uint64 fixedOne = _settled(F, Severity.Critical);
        uint64 openOne = _settled(G, Severity.Critical);
        _record(F, fixedOne, fixedOne + 10 hours);

        vm.prank(client);
        bond.requestExit();
        uint64 at = bond.exitAt(client);
        vm.warp(at);

        bytes32[] memory open = new bytes32[](1);
        uint64[] memory times = new uint64[](1);
        open[0] = G;
        times[0] = openOne;
        // 17 days after disclosure against a 3-day deadline: five deadlines elapsed, so the cap.
        vm.expectEmit(address(bond));
        emit SapperFixBond.LeftOpen(client, G, openOne, 72 hours, BOND / 2);
        vm.expectEmit(address(bond));
        emit SapperFixBond.Exited(client, BOND / 2, BOND / 2);
        vm.prank(keeper);
        bond.settleExit(client, open, times);

        assertEq(sapr.balanceOf(client), BOND / 2);
        assertEq(sapr.balanceOf(treasury), BOND / 2);
        assertEq(sapr.balanceOf(address(bond)), 0);
        assertEq(uint8(bond.outcomeOf(G)), uint8(SapperFixBond.Outcome.LeftOpen));
        (uint32 kept, uint32 missed) = bond.recordOf(client);
        assertEq(kept, 1);
        assertEq(missed, 1);
    }

    function test_leavingInsideADeadlineStillCostsOneStep() public {
        _bond(client, BOND, D7);
        uint64 t = _settled(F, Severity.Medium);
        vm.prank(client);
        bond.requestExit();
        vm.warp(bond.exitAt(client));
        assertLt(block.timestamp - t, bond.deadlineFor(D7, Severity.Medium));

        bytes32[] memory open = new bytes32[](1);
        uint64[] memory times = new uint64[](1);
        open[0] = F;
        times[0] = t;
        vm.prank(keeper);
        bond.settleExit(client, open, times);
        assertEq(sapr.balanceOf(treasury), BOND / 10);
        assertEq(sapr.balanceOf(client), BOND - BOND / 10);
    }

    function test_exitCannotChargeAnotherClientsFindingOrTheSameOneTwice() public {
        address other = makeAddr("other");
        address on = address(new OwnedTarget(other));
        vm.prank(other);
        scope.optIn(on, chain, ROOT, disclosure, "");
        _bond(other, BOND, D24);
        _bond(client, BOND, D24);

        _claimTier(G, on, 0);
        _replay(G, true, RESULT);
        _rate(G, Severity.Critical, keccak256("other cause"));
        uint64 theirs = uint64(block.timestamp);
        uint64 mine = _settled(F, Severity.Critical);

        vm.prank(client);
        bond.requestExit();
        vm.warp(bond.exitAt(client));

        bytes32[] memory open = new bytes32[](1);
        uint64[] memory times = new uint64[](1);
        open[0] = G;
        times[0] = theirs;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.NotCovered.selector, G));
        bond.settleExit(client, open, times);

        open = new bytes32[](2);
        times = new uint64[](2);
        (open[0], open[1]) = (F, F);
        (times[0], times[1]) = (mine, mine);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(SapperFixBond.AlreadyRecorded.selector, F));
        bond.settleExit(client, open, times);

        vm.prank(keeper);
        vm.expectRevert(SapperFixBond.BadInput.selector);
        bond.settleExit(client, open, new uint64[](1));
        assertEq(bond.bondOf(other).amount, BOND);
        assertEq(bond.bondOf(client).amount, BOND);
    }

    function test_recordOutlivesTheBond() public {
        _bond(client, BOND, D24);
        uint64 t = _settled(F, Severity.Critical);
        _record(F, t, t + 30 hours);
        vm.prank(client);
        bond.requestExit();
        vm.warp(bond.exitAt(client));
        vm.prank(keeper);
        bond.settleExit(client, new bytes32[](0), new uint64[](0));

        _bond(client, BOND, D7);
        (uint32 kept, uint32 missed) = bond.recordOf(client);
        assertEq(kept, 0);
        assertEq(missed, 1);
        assertEq(bond.bondOf(client).since, block.timestamp);

        // The old finding stays closed, and anything disclosed before the new bond is outside it.
        uint64 again = _settled(G, Severity.Critical);
        _record(G, again, again + 1 days);
        (kept, missed) = bond.recordOf(client);
        assertEq(kept, 1);
        assertEq(missed, 1);
    }

    function test_holderRewardsGoToTheOwner() public {
        _bond(client, BOND, D24);
        vm.deal(address(sapr), 3 ether);
        sapr.accrue(address(bond), 2 ether);
        vm.deal(address(bond), 0.5 ether);

        vm.expectEmit(address(bond));
        emit SapperFixBond.TokenRewardsClaimed(owner, 2.5 ether);
        vm.prank(makeAddr("anyone"));
        assertEq(bond.claimTokenRewards(), 2.5 ether);

        assertEq(owner.balance, 2.5 ether);
        assertEq(address(bond).balance, 0);
        assertEq(sapr.balanceOf(address(bond)), BOND);
        assertEq(bond.bondOf(client).amount, BOND);
        assertEq(bond.claimTokenRewards(), 0);
    }

    function test_constructorRejectsZeroAddresses() public {
        address[4] memory args = [address(sapr), address(gate), keeper, treasury];
        for (uint256 i; i < 4; ++i) {
            address[4] memory a = args;
            a[i] = address(0);
            vm.expectRevert(SapperFixBond.ZeroAddress.selector);
            new SapperFixBond(a[0], a[1], a[2], a[3], owner);
        }
    }
}
