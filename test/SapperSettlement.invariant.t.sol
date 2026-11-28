// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Fixture} from "./Fixture.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperBurnBuffer} from "../src/SapperBurnBuffer.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {ISapperBountyPot, Severity, priceOf} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";
import {MockUSDG, OwnedTarget} from "./mocks/Mocks.sol";

/// Drives the real scope, pot, checker net and gate through random claim lifecycles.
contract SettlementHandler is Test {
    struct Roles {
        address owner;
        address keeper;
        address resolver;
        address breaker;
        address fixer;
        uint256 agentId;
    }

    MockUSDG public usdg;
    SapperBountyPot public pot;
    SapperCheckerNet public net;
    SapperSettlementGate public gate;
    SapperBurnBuffer public burn;
    Roles public roles;

    address[] public clients;
    address[] public targets;
    address[] public payees;
    address[] public checkers;
    bytes32[] public ids;
    mapping(bytes32 => uint256) public clientOf;

    uint256 public funded;
    uint256 public withdrawn;
    uint256 public settled;
    uint256 public earningsWithdrawn;
    uint256 public bonded;
    uint256 public bondsWithdrawn;
    uint256 public bondsCollected;

    constructor(
        MockUSDG usdg_,
        SapperBountyPot pot_,
        SapperCheckerNet net_,
        SapperSettlementGate gate_,
        SapperBurnBuffer burn_,
        Roles memory roles_,
        address[] memory clients_,
        address[] memory targets_,
        address[] memory checkers_
    ) {
        usdg = usdg_;
        pot = pot_;
        net = net_;
        gate = gate_;
        burn = burn_;
        roles = roles_;
        clients = clients_;
        targets = targets_;
        payees.push(roles_.breaker);
        payees.push(roles_.fixer);
        for (uint256 i; i < checkers_.length; ++i) {
            payees.push(checkers_[i]);
            checkers.push(checkers_[i]);
        }
        payees.push(pot_.treasury());
        payees.push(address(burn_));
    }

    function fund(uint256 c, uint256 amount) external {
        address client = clients[c % clients.length];
        amount = bound(amount, 0, 50_000e6);
        usdg.mint(client, amount);
        vm.startPrank(client);
        usdg.approve(address(pot), amount);
        pot.fund(amount);
        vm.stopPrank();
        funded += amount;
    }

    function withdraw(uint256 c, uint256 amount) external {
        address client = clients[c % clients.length];
        amount = bound(amount, 0, pot.unlockedBalance(client));
        vm.prank(client);
        pot.withdraw(amount);
        withdrawn += amount;
    }

    function setTable(uint256 c, uint128 crit, uint128 high, uint128 med) external {
        vm.prank(clients[c % clients.length]);
        crit = uint128(bound(crit, 0, 20_000e6));
        high = uint128(bound(high, 0, crit < 8_000e6 ? crit : 8_000e6));
        med = uint128(bound(med, 0, high < 2_000e6 ? high : 2_000e6));
        pot.setTable(ISapperBountyPot.Table(crit, high, med, 0));
    }

    function claim(uint256 c) external {
        uint256 eligible;
        for (uint256 i; i < checkers.length; ++i) {
            if (net.isEligible(checkers[i])) ++eligible;
        }
        if (eligible < 3) return;
        uint256 k = c % clients.length;
        bytes32 id = keccak256(abi.encode("finding", ids.length));
        Severity claimed = Severity(c % 4);
        uint256 bond = gate.bondFor(claimed);
        usdg.mint(roles.breaker, bond);
        vm.startPrank(roles.breaker);
        usdg.approve(address(gate), bond);
        gate.postBond(id, claimed);
        vm.stopPrank();
        bonded += bond;
        vm.prank(roles.keeper);
        gate.claim(id, targets[k], uint64(block.chainid), uint64(block.number), id, roles.breaker, roles.agentId, 0);
        vm.roll(block.number + 1);
        net.draw(id);
        ids.push(id);
        clientOf[id] = k;
    }

    function consensus(uint256 i, bool passed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        SapperCheckerNet.Round memory r = net.round(id);
        if (r.finalized || block.timestamp > r.commitEnd) return;
        bytes32 result = passed ? keccak256("replayed") : bytes32(0);
        for (uint256 j; j < r.assigned.length; ++j) {
            address a = r.assigned[j];
            bytes32 commitment = net.commitmentOf(id, a, passed, result, id);
            vm.prank(a);
            net.commit(id, commitment);
        }
        for (uint256 j; j < r.assigned.length; ++j) {
            vm.prank(r.assigned[j]);
            net.reveal(id, passed, result, id);
        }
        net.finalize(id);
    }

    function rate(uint256 i, uint8 severity, uint8 cause) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        if (gate.status(id) != SapperSettlementGate.Status.Confirmed) return;
        bytes32 rootCause = keccak256(abi.encode("cause", cause % 3));
        uint256 k = clientOf[id];
        bytes32 key = keccak256(abi.encode(clients[k], targets[k], uint64(block.chainid), rootCause));
        bool duplicate = gate.rootCauseFinding(key) != 0;
        if (!duplicate && block.timestamp > pot.lockOf(id).expiry) return;

        address[] memory workers = new address[](2);
        workers[0] = roles.breaker;
        workers[1] = roles.fixer;
        uint16[] memory bps = new uint16[](2);
        bps[0] = 7_000;
        bps[1] = 3_000;
        vm.prank(roles.keeper);
        gate.rate(id, Severity(severity % 4), rootCause, workers, bps);
    }

    function dispute(uint256 i, uint8 severity, bool duplicate) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        SapperSettlementGate.Finding memory f = gate.finding(id);
        if (f.status != SapperSettlementGate.Status.Review || block.timestamp >= f.reviewEndsAt) return;
        if (!duplicate && f.severity == Severity.Low) return;
        Severity s = Severity(bound(severity, 0, duplicate ? 3 : uint8(f.severity) - 1));
        vm.prank(f.client);
        gate.dispute(id, s, duplicate ? keccak256("known issue") : bytes32(0), keccak256("evidence"));
        if (net.pendingVote(id).seedBlock == 0) return;
        vm.roll(block.number + 1);
        net.drawVote(id);
    }

    /// Mostly agreeing ballots with the odd dissenter and the odd silent checker.
    function vote(uint256 i, uint256 seed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        SapperCheckerNet.VoteRound memory v = net.voteRound(id);
        if (v.assigned.length == 0 || v.committed != 0 || block.timestamp > v.commitEnd) return;
        Ruling common = Ruling(seed % 3);
        Severity lowered = Severity(bound(seed >> 8, 0, 3));
        for (uint256 j; j < v.assigned.length; ++j) {
            uint256 r = uint256(keccak256(abi.encode(seed, j)));
            (Ruling ruling, Severity s) = r % 5 == 0 ? (Ruling(r % 3), Severity((r >> 8) % 4)) : (common, lowered);
            bytes32 commitment = net.voteCommitmentOf(id, v.assigned[j], ruling, s, bytes32(r));
            vm.prank(v.assigned[j]);
            net.commitVote(id, commitment);
        }
        for (uint256 j; j < v.assigned.length; ++j) {
            uint256 r = uint256(keccak256(abi.encode(seed, j)));
            if ((r >> 16) % 6 == 0) continue;
            (Ruling ruling, Severity s) = r % 5 == 0 ? (Ruling(r % 3), Severity((r >> 8) % 4)) : (common, lowered);
            vm.prank(v.assigned[j]);
            net.revealVote(id, ruling, s, bytes32(r));
        }
    }

    function finalizeVote(uint256 i) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        SapperCheckerNet.VoteRound memory v = net.voteRound(id);
        if (v.assigned.length == 0 || v.finalized) return;
        if (block.timestamp <= v.revealEnd && v.revealed < v.assigned.length) return;
        net.finalizeVote(id);
    }

    function resolve(uint256 i, uint8 severity, bool reject) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        SapperSettlementGate.Finding memory f = gate.finding(id);
        if (f.status != SapperSettlementGate.Status.Disputed) return;
        SapperSettlementGate.Dispute memory d = gate.disputeOf(id);
        if (d.stage != SapperSettlementGate.DisputeStage.Fallback || block.timestamp > d.resolverDeadline) return;
        Severity s = Severity(bound(severity, 0, uint8(f.severity)));
        if (!reject && s < f.severity && block.timestamp >= pot.lockOf(id).expiry) return;
        vm.prank(roles.resolver);
        gate.resolve(id, s, reject);
    }

    function settle(uint256 i) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        ISapperBountyPot.Lock memory l = pot.lockOf(id);
        if (!gate.settleable(id) || l.status != ISapperBountyPot.LockStatus.Locked || block.timestamp > l.expiry) {
            return;
        }
        pot.settle(id);
        settled += l.amount;
    }

    function reclaim(uint256 i) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        ISapperBountyPot.Lock memory l = pot.lockOf(id);
        if (l.status != ISapperBountyPot.LockStatus.Locked || block.timestamp <= l.expiry) return;
        vm.prank(makeAddr("anyone"));
        pot.reclaimExpired(id);
    }

    function withdrawEarnings(uint256 p, uint256 amount) external {
        address payee = payees[p % payees.length];
        if (payee == address(burn)) {
            vm.prank(roles.owner);
            earningsWithdrawn += burn.collect(pot);
            return;
        }
        amount = bound(amount, 0, pot.earningsOf(payee));
        vm.prank(payee);
        pot.withdrawEarnings(amount);
        earningsWithdrawn += amount;
    }

    function withdrawBonds(uint256 amount) external {
        amount = bound(amount, 0, gate.bondCredit(roles.breaker));
        vm.prank(roles.breaker);
        gate.withdrawBondCredit(amount);
        bondsWithdrawn += amount;
    }

    function collectBonds() external {
        bondsCollected += gate.collectSlashedBonds();
    }

    function releaseBond(uint256 i) external {
        if (ids.length == 0) return;
        bytes32 id = ids[i % ids.length];
        if (gate.bondOf(id, roles.breaker).status != SapperSettlementGate.BondStatus.Held) return;
        if (pot.lockOf(id).status != ISapperBountyPot.LockStatus.Refunded) return;
        gate.releaseBond(id);
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 0, 3 days));
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function clientCount() external view returns (uint256) {
        return clients.length;
    }

    function payeeCount() external view returns (uint256) {
        return payees.length;
    }

    function checkerCount() external view returns (uint256) {
        return checkers.length;
    }
}

contract SapperSettlementInvariantTest is Fixture {
    SettlementHandler handler;
    address netTreasury = makeAddr("netTreasury");

    function setUp() public override {
        super.setUp();
        vm.startPrank(owner);
        net.setWindows(1 days, 1 days);
        net.setTreasury(netTreasury);
        gate.setBondTable(ISapperBountyPot.Table(500e6, 200e6, 50e6, 0));
        vm.stopPrank();
        for (uint256 i = 3; i < 10; ++i) {
            checkers.push(_stake(string.concat("checker", vm.toString(i)), CHECKER_STAKE));
        }

        address[] memory clients = new address[](3);
        address[] memory targets = new address[](3);
        clients[0] = client;
        targets[0] = target;
        for (uint256 i = 1; i < 3; ++i) {
            clients[i] = makeAddr(string.concat("client", vm.toString(i)));
            targets[i] = address(new OwnedTarget(clients[i]));
            vm.prank(clients[i]);
            scope.optIn(targets[i], chain, ROOT, disclosure, "");
        }

        handler = new SettlementHandler(
            usdg,
            pot,
            net,
            gate,
            burn,
            SettlementHandler.Roles(owner, keeper, resolver, breaker, fixer, agentId),
            clients,
            targets,
            checkers
        );
        targetContract(address(handler));
    }

    function invariant_balanceEqualsPotsPlusEarnings() public view {
        assertEq(usdg.balanceOf(address(pot)), _clientTotal() + _earningsTotal());
    }

    function invariant_flowsConserve() public view {
        assertEq(handler.funded() - handler.withdrawn() - handler.earningsWithdrawn(), usdg.balanceOf(address(pot)));
        assertEq(_earningsTotal() + handler.earningsWithdrawn(), handler.settled());
    }

    function invariant_lockedEqualsOpenLocks() public view {
        uint256 open;
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            ISapperBountyPot.Lock memory l = pot.lockOf(handler.ids(i));
            if (l.status == ISapperBountyPot.LockStatus.Locked) open += l.amount;
        }
        uint256 locked;
        for (uint256 i; i < handler.clientCount(); ++i) {
            locked += pot.lockedBalance(handler.clients(i));
        }
        assertEq(locked, open);
    }

    function invariant_lockMatchesFindingStatus() public view {
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            bytes32 id = handler.ids(i);
            SapperSettlementGate.Status s = gate.status(id);
            ISapperBountyPot.Lock memory l = pot.lockOf(id);
            assertLe(l.amount, priceOf(l.terms, l.severity));
            if (s == SapperSettlementGate.Status.Rejected) {
                assertTrue(
                    l.status == ISapperBountyPot.LockStatus.Released || l.status == ISapperBountyPot.LockStatus.Refunded
                );
            } else if (s == SapperSettlementGate.Status.Settled) {
                assertEq(uint8(l.status), uint8(ISapperBountyPot.LockStatus.Settled));
            } else if (s == SapperSettlementGate.Status.Expired) {
                assertEq(uint8(l.status), uint8(ISapperBountyPot.LockStatus.Refunded));
            } else {
                assertEq(uint8(l.status), uint8(ISapperBountyPot.LockStatus.Locked));
            }
            if (s == SapperSettlementGate.Status.Review || s == SapperSettlementGate.Status.Disputed) {
                assertEq(uint8(l.severity), uint8(gate.finding(id).severity));
            }
        }
    }

    function invariant_bondsConserved() public view {
        assertEq(
            gate.heldBonds() + gate.bondCredit(breaker) + handler.bondsWithdrawn() + gate.slashedBonds()
                + handler.bondsCollected(),
            handler.bonded()
        );
        assertEq(usdg.balanceOf(address(gate)), gate.heldBonds() + gate.bondCredit(breaker) + gate.slashedBonds());
        uint256 held;
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            bytes32 id = handler.ids(i);
            SapperSettlementGate.Bond memory b = gate.bondOf(id, breaker);
            held += b.amount;
            assertLe(b.amount, priceOf(b.terms, b.severity));
            SapperSettlementGate.Status s = gate.status(id);
            bool closed = s == SapperSettlementGate.Status.Settled || s == SapperSettlementGate.Status.Rejected
                || s == SapperSettlementGate.Status.Expired;
            if (closed) assertEq(b.amount, 0);
            if (s == SapperSettlementGate.Status.Review || s == SapperSettlementGate.Status.Disputed) {
                assertEq(uint8(b.severity), uint8(gate.finding(id).severity));
            }
        }
        assertEq(held, gate.heldBonds());
    }

    function invariant_checkerStakeConserved() public view {
        uint256 staked;
        for (uint256 i; i < handler.checkerCount(); ++i) {
            staked += net.checkerOf(handler.checkers(i)).stake;
        }
        assertEq(usdg.balanceOf(address(net)), staked);
        assertEq(staked + usdg.balanceOf(netTreasury), handler.checkerCount() * CHECKER_STAKE);
    }

    function invariant_disputeStageMatchesStatus() public view {
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            bytes32 id = handler.ids(i);
            SapperSettlementGate.DisputeStage stage = gate.disputeOf(id).stage;
            bool live = gate.status(id) == SapperSettlementGate.Status.Disputed;
            if (live) {
                assertTrue(
                    stage == SapperSettlementGate.DisputeStage.Voting
                        || stage == SapperSettlementGate.DisputeStage.Fallback
                );
            }
            SapperCheckerNet.VoteRound memory v = net.voteRound(id);
            if (stage == SapperSettlementGate.DisputeStage.Voted) assertTrue(v.finalized && v.quorum);
            if (live && stage == SapperSettlementGate.DisputeStage.Voting && v.finalized) {
                assertGe(block.timestamp, pot.lockOf(id).expiry);
            }
        }
    }

    function _clientTotal() private view returns (uint256 total) {
        for (uint256 i; i < handler.clientCount(); ++i) {
            address c = handler.clients(i);
            total += pot.unlockedBalance(c) + pot.lockedBalance(c);
        }
    }

    function _earningsTotal() private view returns (uint256 total) {
        for (uint256 i; i < handler.payeeCount(); ++i) {
            total += pot.earningsOf(handler.payees(i));
        }
    }
}
