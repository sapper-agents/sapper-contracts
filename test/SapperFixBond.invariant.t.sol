// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SapperFixBond} from "../src/SapperFixBond.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {MockSapr, StubGate} from "./mocks/FixBondMocks.sol";

contract FixBondHandler is Test {
    struct Open {
        bytes32 id;
        address client;
        uint64 disclosedAt;
        Severity severity;
    }

    SapperFixBond public bond;
    MockSapr public sapr;
    StubGate public gate;
    address public verifier;
    address public treasury;

    address[3] public clients = [makeAddr("c0"), makeAddr("c1"), makeAddr("c2")];
    uint32[3] presets = [uint32(24 hours), 72 hours, 7 days];
    Open[] public open;
    uint256 nonce;

    uint256 public deposited;
    uint256 public returned;
    uint256 public offRule;
    uint256 public overCap;

    constructor(SapperFixBond bond_, MockSapr sapr_, StubGate gate_, address verifier_, address treasury_) {
        bond = bond_;
        sapr = sapr_;
        gate = gate_;
        verifier = verifier_;
        treasury = treasury_;
    }

    modifier noForfeit() {
        uint256 before = sapr.balanceOf(treasury);
        _;
        if (sapr.balanceOf(treasury) != before) ++offRule;
    }

    function bondOrAdd(uint256 c, uint256 amount, uint8 preset) external noForfeit {
        address client = clients[c % 3];
        amount = bound(amount, 1, 1e26);
        SapperFixBond.Bond memory b = bond.bondOf(client);
        if (b.exitRequestedAt != 0) return;
        sapr.mint(client, amount);
        vm.startPrank(client);
        sapr.approve(address(bond), amount);
        if (b.amount == 0) bond.bond(amount, presets[preset % 3]);
        else bond.add(amount);
        vm.stopPrank();
        deposited += amount;
    }

    function disclose(uint256 c, uint8 sev) external noForfeit {
        if (open.length >= 12) return;
        address client = clients[c % 3];
        bytes32 id = keccak256(abi.encode("finding", ++nonce));
        Severity severity = Severity(bound(sev, 1, 3));
        gate.set(id, client, SapperSettlementGate.Status.Settled, severity, 0, keccak256(abi.encode(id)));
        open.push(Open(id, client, uint64(block.timestamp), severity));
    }

    function pass(uint32 dt) external noForfeit {
        vm.warp(block.timestamp + bound(dt, 1, 20 days));
    }

    function strangerPokes(address who, uint256 i, uint64 fixedAt) external noForfeit {
        if (who == verifier || open.length == 0) return;
        Open memory o = open[i % open.length];
        vm.startPrank(who);
        try bond.recordFix(o.id, o.disclosedAt, fixedAt) {
            ++offRule;
        } catch {}
        try bond.settleExit(o.client, new bytes32[](0), new uint64[](0)) {
            ++offRule;
        } catch {}
        vm.stopPrank();
    }

    function recordFix(uint256 i, uint64 when) external {
        if (open.length == 0) return;
        uint256 at = i % open.length;
        Open memory o = open[at];
        SapperFixBond.Bond memory b = bond.bondOf(o.client);
        uint64 fixedAt = uint64(bound(when, o.disclosedAt, block.timestamp));
        uint256 before = sapr.balanceOf(treasury);

        vm.prank(verifier);
        try bond.recordFix(o.id, o.disclosedAt, fixedAt) {
            uint256 took = sapr.balanceOf(treasury) - before;
            uint256 bps = bond.forfeitBps(fixedAt - o.disclosedAt, bond.deadlineFor(b.deadline, o.severity));
            if (took != uint256(b.amount) * bps / 10_000) ++offRule;
            if (took > uint256(b.amount) / 2) ++overCap;
            _close(at);
        } catch {
            // Outside the promise: no bond, disclosed before it or after its exit notice.
            if (sapr.balanceOf(treasury) != before) ++offRule;
            bool covered = b.amount != 0 && o.disclosedAt >= b.since
                && (b.exitRequestedAt == 0 || o.disclosedAt < b.exitRequestedAt + 7 days);
            if (covered) ++offRule;
            else _close(at);
        }
    }

    function requestExit(uint256 c) external noForfeit {
        address client = clients[c % 3];
        SapperFixBond.Bond memory b = bond.bondOf(client);
        if (b.amount == 0 || b.exitRequestedAt != 0) return;
        vm.prank(client);
        bond.requestExit();
    }

    function settleExit(uint256 c) external {
        address client = clients[c % 3];
        SapperFixBond.Bond memory b = bond.bondOf(client);
        if (b.exitRequestedAt == 0 || block.timestamp < b.exitRequestedAt + 14 days) return;

        uint256 n;
        for (uint256 i; i < open.length; ++i) {
            if (_covered(open[i], client, b)) ++n;
        }
        bytes32[] memory ids = new bytes32[](n);
        uint64[] memory times = new uint64[](n);
        uint256 expected;
        uint256 left = b.amount;
        n = 0;
        for (uint256 i; i < open.length; ++i) {
            if (!_covered(open[i], client, b)) continue;
            (ids[n], times[n]) = (open[i].id, open[i].disclosedAt);
            ++n;
            uint256 bps = bond.forfeitBps(
                block.timestamp - open[i].disclosedAt, bond.deadlineFor(b.deadline, open[i].severity)
            );
            if (bps == 0) bps = 1_000;
            uint256 part = left * bps / 10_000;
            expected += part;
            left -= part;
        }

        uint256 before = sapr.balanceOf(treasury);
        uint256 held = sapr.balanceOf(client);
        vm.prank(verifier);
        bond.settleExit(client, ids, times);
        if (sapr.balanceOf(treasury) - before != expected) ++offRule;
        if (sapr.balanceOf(client) - held != left) ++offRule;
        returned += left;
        for (uint256 i = open.length; i > 0; --i) {
            if (open[i - 1].client == client) _close(i - 1);
        }
    }

    function withdraw(uint256 c) external noForfeit {
        address client = clients[c % 3];
        SapperFixBond.Bond memory b = bond.bondOf(client);
        if (b.exitRequestedAt == 0 || block.timestamp < b.exitRequestedAt + 17 days) return;
        vm.prank(client);
        bond.withdraw();
        returned += b.amount;
        for (uint256 i = open.length; i > 0; --i) {
            if (open[i - 1].client == client) _close(i - 1);
        }
    }

    function sumOfBonds() external view returns (uint256 sum) {
        for (uint256 i; i < 3; ++i) {
            sum += bond.bondOf(clients[i]).amount;
        }
    }

    function openCount() external view returns (uint256) {
        return open.length;
    }

    function _covered(Open memory o, address client, SapperFixBond.Bond memory b) private pure returns (bool) {
        return o.client == client && o.disclosedAt >= b.since && o.disclosedAt < b.exitRequestedAt + 7 days;
    }

    function _close(uint256 at) private {
        open[at] = open[open.length - 1];
        open.pop();
    }
}

contract SapperFixBondInvariantTest is Test {
    MockSapr sapr;
    StubGate gate;
    SapperFixBond bond;
    FixBondHandler handler;
    address treasury = makeAddr("treasury");

    function setUp() public {
        vm.warp(1_800_000_000);
        sapr = new MockSapr();
        gate = new StubGate();
        address verifier = makeAddr("verifier");
        bond = new SapperFixBond(address(sapr), address(gate), verifier, treasury, makeAddr("owner"));
        handler = new FixBondHandler(bond, sapr, gate, verifier, treasury);
        targetContract(address(handler));
    }

    function invariant_tokensAreConserved() public view {
        assertEq(sapr.balanceOf(address(bond)), bond.totalBonded());
        assertEq(bond.totalBonded(), handler.sumOfBonds());
        assertEq(handler.deposited(), bond.totalBonded() + sapr.balanceOf(treasury) + handler.returned());
    }

    function invariant_forfeitsFollowTheRule() public view {
        assertEq(handler.offRule(), 0);
        assertEq(handler.overCap(), 0);
    }

    function invariant_openFindingsAreNeverMarked() public view {
        for (uint256 i; i < handler.openCount(); ++i) {
            (bytes32 id,,,) = handler.open(i);
            assertEq(uint8(bond.outcomeOf(id)), uint8(SapperFixBond.Outcome.None));
        }
    }
}
