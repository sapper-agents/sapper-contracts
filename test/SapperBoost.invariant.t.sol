// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {MockRewardSapr, MockFindings} from "./mocks/BoostMocks.sol";

/// Random boosts, notices, withdrawals, claims, checkpoints, status changes, payouts and holder
/// rewards. Every call that is expected to fail is asserted to fail for a known reason.
contract BoostHandler is Test {
    uint64 public constant CHAIN = 99901;
    uint256 public constant NOTICE = 7 days;
    uint256 constant MAX_FINDINGS = 24;
    uint8 constant CLAIMED = 1;
    uint8 constant CONFIRMED = 2;
    uint8 constant REVIEW = 3;
    uint8 constant DISPUTED = 4;
    uint8 constant SETTLED = 5;
    uint8 constant REJECTED = 6;
    uint8 constant EXPIRED = 7;

    SapperBoost public boost;
    MockRewardSapr public sapr;
    MockFindings public findings;

    address[] public actors;
    address[] public targets;
    address[] public payees;
    bytes32[] public ids;
    bytes32[] public paidIds;

    uint256 public deposited;
    uint256 public withdrawn;
    uint256 public paid;
    uint256 public collected;
    uint256 public rewardsArrived;
    uint256 public rewardsCollected;
    mapping(bytes32 => uint256) public payCount;

    constructor(SapperBoost boost_, MockRewardSapr sapr_, MockFindings findings_) {
        boost = boost_;
        sapr = sapr_;
        findings = findings_;
        for (uint256 i; i < 4; ++i) {
            actors.push(address(uint160(0xB0057 + i)));
        }
        for (uint256 i; i < 3; ++i) {
            targets.push(address(uint160(0x7A26E7 + i)));
        }
        for (uint256 i; i < 5; ++i) {
            payees.push(address(uint160(0x9A1EE + i)));
        }
    }

    /// Nothing but a payout may change what a finding holds while it stays open.
    modifier stakesUnchanged() {
        uint256[] memory before = _stakes();
        _;
        for (uint256 i; i < before.length; ++i) {
            if (boost.checkpointOf(ids[i]).state != SapperBoost.State.Open) continue;
            assertEq(boost.atStake(ids[i]), before[i], "stake behind an open finding moved without a payout");
        }
    }

    function boostTokens(uint256 actorSeed, uint256 targetSeed, uint256 amount) external stakesUnchanged {
        address who = actors[actorSeed % actors.length];
        address target = targets[targetSeed % targets.length];
        amount = bound(amount, 1, 1e24);
        sapr.mint(who, amount);
        vm.startPrank(who);
        sapr.approve(address(boost), amount);
        boost.boost(target, CHAIN, amount);
        vm.stopPrank();
        deposited += amount;
    }

    function request(uint256 actorSeed, uint256 targetSeed) external stakesUnchanged {
        vm.prank(actors[actorSeed % actors.length]);
        try boost.requestUnboost(targets[targetSeed % targets.length], CHAIN) {}
        catch (bytes memory reason) {
            _expect(reason, SapperBoost.NoBoost.selector);
        }
    }

    function cancel(uint256 actorSeed, uint256 targetSeed) external stakesUnchanged {
        vm.prank(actors[actorSeed % actors.length]);
        try boost.cancelUnboost(targets[targetSeed % targets.length], CHAIN) {}
        catch (bytes memory reason) {
            _expect(reason, SapperBoost.NoNotice.selector);
        }
    }

    function withdraw(uint256 actorSeed, uint256 targetSeed) external stakesUnchanged {
        address who = actors[actorSeed % actors.length];
        address target = targets[targetSeed % targets.length];
        (uint256 assets, uint256 held,,) = boost.positionOf(who, target, CHAIN);
        vm.prank(who);
        try boost.withdraw(target, CHAIN) returns (uint256 amount) {
            assertEq(amount, assets - held, "withdrawal is the part no finding holds");
            (uint256 left, uint256 stillHeld,,) = boost.positionOf(who, target, CHAIN);
            assertEq(left, held);
            assertEq(stillHeld, held);
            withdrawn += amount;
        } catch (bytes memory reason) {
            bytes4 selector = bytes4(reason);
            assertTrue(
                selector == SapperBoost.NoNotice.selector || selector == SapperBoost.NoticeRunning.selector
                    || selector == SapperBoost.NoticeLapsed.selector || selector == SapperBoost.HeldForFinding.selector,
                "unexpected withdraw failure"
            );
        }
    }

    /// A claim, checkpointed at once two times in three, as the keeper does.
    function claim(uint256 targetSeed) external stakesUnchanged {
        if (ids.length == MAX_FINDINGS) return;
        bytes32 id = bytes32(ids.length + 1);
        findings.open(id, targets[targetSeed % targets.length], CHAIN);
        ids.push(id);
        if (targetSeed % 3 != 0) boost.checkpoint(id);
    }

    /// Takes an open finding straight to a rated settlement.
    function settle(uint256 idSeed, uint256 roll) external {
        if (ids.length == 0) return;
        bytes32 id = ids[idSeed % ids.length];
        uint8 status = findings.finding(id).status;
        if (status == 0 || status > DISPUTED) return;
        _setPayees(id, roll >> 16);
        findings.set(id, SETTLED, uint8(roll % 4));
    }

    /// Gives notice, waits it out and withdraws.
    function exit(uint256 actorSeed, uint256 targetSeed) external stakesUnchanged {
        address who = actors[actorSeed % actors.length];
        address target = targets[targetSeed % targets.length];
        vm.startPrank(who);
        try boost.requestUnboost(target, CHAIN) {
            vm.warp(block.timestamp + NOTICE);
            (uint256 assets, uint256 held,,) = boost.positionOf(who, target, CHAIN);
            try boost.withdraw(target, CHAIN) returns (uint256 amount) {
                assertEq(amount, assets - held);
                withdrawn += amount;
            } catch (bytes memory reason) {
                _expect(reason, SapperBoost.HeldForFinding.selector);
                assertEq(assets, held, "an unheld part was refused");
            }
        } catch (bytes memory reason) {
            _expect(reason, SapperBoost.NoBoost.selector);
        }
        vm.stopPrank();
    }

    function checkpoint(uint256 idSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[idSeed % ids.length];
        uint8 status = findings.finding(id).status;
        bool fresh = boost.checkpointOf(id).state == SapperBoost.State.None;
        try boost.checkpoint(id) {
            assertTrue(fresh && (status == CLAIMED || status == CONFIRMED), "checkpoint outside its window");
        } catch (bytes memory reason) {
            _expect(reason, fresh ? SapperBoost.NotClaimed.selector : SapperBoost.AlreadyCheckpointed.selector);
        }
    }

    /// Moves a finding one legal step through the gate's lifecycle.
    function advance(uint256 idSeed, uint256 roll) external {
        if (ids.length == 0) return;
        bytes32 id = ids[idSeed % ids.length];
        uint8 status = findings.finding(id).status;
        uint8 severity = findings.finding(id).severity;
        if (status == CLAIMED) {
            status = roll % 4 == 0 ? REJECTED : CONFIRMED;
        } else if (status == CONFIRMED) {
            status = roll % 8 == 0 ? REJECTED : roll % 8 == 1 ? EXPIRED : REVIEW;
            if (status == REVIEW) {
                severity = uint8((roll >> 8) % 4);
                _setPayees(id, roll >> 16);
            }
        } else if (status == REVIEW) {
            status = roll % 8 == 0 ? DISPUTED : roll % 8 == 1 ? EXPIRED : SETTLED;
        } else if (status == DISPUTED) {
            status = roll % 4 == 0 ? REJECTED : roll % 4 == 1 ? EXPIRED : REVIEW;
            if (status == REVIEW) severity = uint8(bound(roll >> 8, 0, severity));
        } else {
            return;
        }
        findings.set(id, status, severity);
    }

    function pay(uint256 idSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[idSeed % ids.length];
        uint8 status = findings.finding(id).status;
        uint8 severity = findings.finding(id).severity;
        bool open = boost.checkpointOf(id).state == SapperBoost.State.Open;
        uint256 stake = boost.atStake(id);
        uint256 owedBefore = _owed();
        try boost.pay(id) returns (uint256 amount) {
            assertTrue(open && status == SETTLED, "paid without a settled, checkpointed finding");
            assertLe(amount, stake);
            bool clean = findings.finding(id).client == address(0);
            if (severity == 3 && clean) assertEq(amount, stake, "a Critical takes everything held for it");
            if (severity == 0) assertEq(amount, 0);
            assertEq(_owed() - owedBefore, amount, "credits equal the payout");
            paid += amount;
            payCount[id]++;
            paidIds.push(id);
        } catch (bytes memory reason) {
            _expect(reason, open ? SapperBoost.NotSettled.selector : SapperBoost.NotOpen.selector);
        }
    }

    function release(uint256 idSeed) external stakesUnchanged {
        if (ids.length == 0) return;
        bytes32 id = ids[idSeed % ids.length];
        uint8 status = findings.finding(id).status;
        SapperBoost.Checkpoint memory c = boost.checkpointOf(id);
        bool open = c.state == SapperBoost.State.Open;
        bool stale = status != SETTLED && block.timestamp > c.at + boost.maxOpen();
        bool last = block.timestamp > c.at + 2 * boost.maxOpen();
        try boost.release(id) {
            assertTrue(open && (status == REJECTED || status == EXPIRED || stale || last), "released a live finding");
        } catch (bytes memory reason) {
            _expect(reason, open ? SapperBoost.FindingStillOpen.selector : SapperBoost.NotOpen.selector);
        }
    }

    function collect(uint256 payeeSeed) external stakesUnchanged {
        address payee = payees[payeeSeed % payees.length];
        uint256 due = boost.owed(payee);
        if (due == 0) return;
        vm.prank(actors[payeeSeed % actors.length]);
        boost.collect(payee);
        collected += due;
    }

    function reward(uint256 amount) external stakesUnchanged {
        amount = bound(amount, 0, 100 ether);
        vm.deal(address(this), amount);
        sapr.accrue{value: amount}(address(boost));
        rewardsArrived += amount;
        boost.claimTokenRewards();
    }

    function collectRewards(uint256 actorSeed, uint256 targetSeed) external stakesUnchanged {
        address who = actors[actorSeed % actors.length];
        address target = targets[targetSeed % targets.length];
        uint256 pending = boost.pendingRewards(who, target, CHAIN);
        vm.prank(who);
        try boost.collectRewards(target, CHAIN) returns (uint256 amount) {
            assertEq(amount, pending);
            rewardsCollected += amount;
        } catch (bytes memory reason) {
            assertEq(pending, 0);
            _expect(reason, SapperBoost.NothingOwed.selector);
        }
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1 hours, 4 days));
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function paidCount() external view returns (uint256) {
        return paidIds.length;
    }

    function owedTotal() external view returns (uint256) {
        return _owed();
    }

    function _owed() private view returns (uint256 total) {
        for (uint256 i; i < payees.length; ++i) {
            total += boost.owed(payees[i]);
        }
    }

    function _stakes() private view returns (uint256[] memory stakes) {
        stakes = new uint256[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            stakes[i] = boost.atStake(ids[i]);
        }
    }

    function _setPayees(bytes32 id, uint256 roll) private {
        address[] memory workers = new address[](2);
        uint16[] memory bps = new uint16[](2);
        workers[0] = payees[0];
        workers[1] = payees[1];
        bps[0] = uint16(roll % 10_001);
        bps[1] = 10_000 - bps[0];
        address[] memory checkers = new address[](2 + (roll >> 32) % 2);
        for (uint256 i; i < checkers.length; ++i) {
            checkers[i] = payees[2 + i];
        }
        findings.setPayees(id, workers, bps, checkers);
        // One finding in four names a payee as the contract's own client, whose share must stay behind.
        if ((roll >> 40) % 4 == 0) findings.setClient(id, payees[(roll >> 48) % payees.length]);
    }

    function _expect(bytes memory reason, bytes4 selector) private pure {
        assertEq(bytes4(reason), selector, "unexpected failure");
    }
}

contract SapperBoostInvariantTest is Test {
    MockRewardSapr sapr;
    MockFindings findings;
    SapperBoost boost;
    BoostHandler handler;

    uint64 constant CHAIN = 99901;
    uint256 constant NOTICE = 7 days;

    function setUp() public {
        vm.warp(1_795_000_000);
        sapr = new MockRewardSapr();
        findings = new MockFindings();
        boost = new SapperBoost(address(sapr), address(findings), NOTICE, 3 days, 120 days);
        handler = new BoostHandler(boost, sapr, findings);
        targetContract(address(handler));
    }

    function invariant_tokensAreConserved() public view {
        uint256 balance = sapr.balanceOf(address(boost));
        assertEq(balance, boost.totalBoosted() + handler.owedTotal());
        assertEq(balance, handler.deposited() - handler.withdrawn() - handler.collected());
        assertEq(handler.paid(), handler.owedTotal() + handler.collected());
    }

    function invariant_poolsAddUp() public view {
        uint256 total;
        for (uint256 t; t < 3; ++t) {
            address target = handler.targets(t);
            (uint256 assets, uint256 rounds,) = boost.poolOf(target, CHAIN);
            uint256 sum;
            for (uint256 i; i < rounds; ++i) {
                (uint256 shares, uint256 inRound) = boost.roundOf(target, CHAIN, i);
                assertLe(inRound, shares, "a share is never worth more than a token");
                if (i == rounds - 1) assertEq(inRound, shares, "the open round is one to one");
                sum += inRound;
            }
            assertEq(sum, assets);
            assertEq(boost.boostOf(target, CHAIN), assets);

            uint256 positions;
            for (uint256 a; a < 4; ++a) {
                (uint256 worth,,,) = boost.positionOf(handler.actors(a), target, CHAIN);
                positions += worth;
            }
            assertLe(positions, assets);
            total += assets;
        }
        assertEq(total, boost.totalBoosted());
    }

    function invariant_everyPayoutHasOneSettledFinding() public view {
        for (uint256 i; i < handler.paidCount(); ++i) {
            bytes32 id = handler.paidIds(i);
            assertEq(findings.finding(id).status, 5);
            assertEq(handler.payCount(id), 1);
            assertEq(uint8(boost.checkpointOf(id).state), uint8(SapperBoost.State.Paid));
        }
    }

    function invariant_holdsMatchOpenFindings() public view {
        for (uint256 t; t < 3; ++t) {
            address target = handler.targets(t);
            uint256 expected;
            for (uint256 i; i < handler.idCount(); ++i) {
                SapperBoost.Checkpoint memory c = boost.checkpointOf(handler.ids(i));
                if (c.state == SapperBoost.State.Open && c.target == target && c.upTo > expected) expected = c.upTo;
            }
            (,, uint256 heldUpTo) = boost.poolOf(target, CHAIN);
            assertEq(heldUpTo, expected);
        }
    }

    /// With no finding open on a contract, every booster can give notice and leave with what its boost is worth.
    function invariant_boostersCanExitWhenNothingIsOpen() public {
        for (uint256 t; t < 3; ++t) {
            address target = handler.targets(t);
            (,, uint256 heldUpTo) = boost.poolOf(target, CHAIN);
            if (heldUpTo != 0) continue;
            for (uint256 a; a < 4; ++a) {
                address who = handler.actors(a);
                (uint256 worth,,,) = boost.positionOf(who, target, CHAIN);
                uint256 balance = sapr.balanceOf(who);
                uint256 snap = vm.snapshotState();
                vm.startPrank(who);
                try boost.requestUnboost(target, CHAIN) {
                    vm.warp(block.timestamp + NOTICE);
                    assertEq(boost.withdraw(target, CHAIN), worth);
                    assertEq(sapr.balanceOf(who), balance + worth);
                } catch (bytes memory reason) {
                    assertEq(bytes4(reason), SapperBoost.NoBoost.selector);
                    assertEq(worth, 0);
                }
                vm.stopPrank();
                vm.revertToState(snap);
            }
        }
    }

    /// While a finding is open, the boosters it holds cannot take a token of that stake out.
    function invariant_heldBoostCannotLeave() public {
        for (uint256 t; t < 3; ++t) {
            address target = handler.targets(t);
            for (uint256 a; a < 4; ++a) {
                address who = handler.actors(a);
                (uint256 worth, uint256 held,,) = boost.positionOf(who, target, CHAIN);
                if (held == 0) continue;
                uint256 snap = vm.snapshotState();
                vm.startPrank(who);
                boost.requestUnboost(target, CHAIN);
                vm.warp(block.timestamp + NOTICE);
                try boost.withdraw(target, CHAIN) returns (uint256 amount) {
                    assertEq(amount, worth - held);
                } catch (bytes memory reason) {
                    assertEq(bytes4(reason), SapperBoost.HeldForFinding.selector);
                }
                (, uint256 stillHeld,,) = boost.positionOf(who, target, CHAIN);
                assertEq(stillHeld, held);
                vm.stopPrank();
                vm.revertToState(snap);
            }
        }
    }

    function invariant_holderRewardsAreCovered() public view {
        assertGe(address(boost).balance, boost.rewardsReserved());
        assertEq(address(boost).balance, handler.rewardsArrived() - handler.rewardsCollected());
        uint256 claims;
        for (uint256 a; a < 4; ++a) {
            address who = handler.actors(a);
            uint256 counted = boost.rewardsOwed(who);
            claims += counted;
            for (uint256 t; t < 3; ++t) {
                claims += boost.pendingRewards(who, handler.targets(t), CHAIN) - counted;
            }
        }
        assertLe(claims, boost.rewardsReserved());
    }
}
