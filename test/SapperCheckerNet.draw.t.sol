// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {Ruling} from "../src/interfaces/ISapperCheckerNet.sol";
import {MockUSDG, MockArbSys, NumberOnlyArbSys} from "./mocks/Mocks.sol";
import {MockGate} from "./mocks/MockGate.sol";

/// A checker net behind a mock gate, and the claimant the two-step draw is built against: one
/// that tries finding ids until the newest block hash it knows seats both of its own checkers.
abstract contract DrawBench is Test {
    MockUSDG usdg;
    MockGate gate;
    SapperCheckerNet net;
    address[] pool;

    uint256 constant MIN = 100e6;
    uint256 constant TRIALS = 40;
    uint256 constant CANDIDATES = 64;

    function _deploy(uint256 checkers) internal {
        usdg = new MockUSDG();
        gate = new MockGate();
        net = new SapperCheckerNet(address(usdg), makeAddr("treasury"), MIN, address(this));
        net.setGate(address(gate));
        gate.setCheckerNet(net);
        for (uint256 i; i < checkers; ++i) {
            pool.push(_stake(string.concat("checker", vm.toString(i)), MIN));
        }
    }

    function _stake(string memory label, uint256 amount) internal returns (address c) {
        c = makeAddr(label);
        usdg.mint(c, amount);
        vm.startPrank(c);
        usdg.approve(address(net), amount);
        net.stake(amount);
        vm.stopPrank();
    }

    /// Ends the block that held the last request with `hash` and starts the next one.
    function _seal(bytes32 hash) internal virtual;

    function _drawWith(bytes32 id, bytes32 hash) internal returns (address[] memory) {
        gate.open(id, 3, new address[](0));
        _seal(hash);
        net.draw(id);
        return net.round(id).assigned;
    }

    /// Whether the claimant's two checkers, the first two in the pool, hold the round.
    function _captured(address[] memory drawn) internal view returns (bool) {
        uint256 mine;
        for (uint256 i; i < drawn.length; ++i) {
            if (drawn[i] == pool[0] || drawn[i] == pool[1]) ++mine;
        }
        return mine == 2;
    }

    /// The old draw was seeded by a hash the claimant already had, so trying ids against it found a
    /// captured round almost every time. The same search against the hash it has now says nothing
    /// about the hash of the block its request lands in.
    function _grind(function(uint256) view returns (bytes32, bytes32) hashes)
        internal
        returns (uint256 found, uint256 captured)
    {
        for (uint256 t; t < TRIALS; ++t) {
            (bytes32 known, bytes32 unknown) = hashes(t);
            for (uint256 k; k < CANDIDATES; ++k) {
                bytes32 id = keccak256(abi.encode("candidate", t, k));
                uint256 snapshot = vm.snapshotState();
                bool wins = _captured(_drawWith(id, known));
                vm.revertToState(snapshot);
                if (!wins) continue;
                ++found;
                if (_captured(_drawWith(id, unknown))) ++captured;
                break;
            }
        }
    }
}

contract SapperCheckerNetDrawTest is DrawBench {
    bytes32 constant F = keccak256("finding");
    bytes32 constant G = keccak256("another finding");

    event RoundRequested(bytes32 indexed findingId, uint64 seedBlock, bool restricted);
    event RoundOpened(bytes32 indexed findingId, address[] checkers, uint64 commitEnd, uint64 revealEnd);

    function setUp() public {
        _deploy(10);
        vm.roll(1_000);
    }

    function _seal(bytes32 hash) internal override {
        vm.roll(block.number + 1);
        if (hash != 0) vm.setBlockhash(block.number - 1, hash);
    }

    function _localHashes(uint256 t) internal pure returns (bytes32, bytes32) {
        return (keccak256(abi.encode("known", t)), keccak256(abi.encode("unknown", t)));
    }

    function test_aRoundIsRequestedInOneBlockAndDrawnInALaterOne() public {
        vm.expectEmit();
        emit RoundRequested(F, 1_000, false);
        gate.open(F, 3, new address[](0));
        assertEq(net.round(F).assigned.length, 0);
        assertEq(net.pendingRound(F).seedBlock, 1_000);
        assertEq(net.pendingRound(F).size, 3);
        for (uint256 i; i < pool.length; ++i) {
            assertEq(net.checkerOf(pool[i]).openRounds, 0);
        }

        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.DrawNotReady.selector, uint64(1_000)));
        net.draw(F);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.RoundExists.selector, F));
        gate.open(F, 3, new address[](0));
        vm.prank(pool[0]);
        vm.expectRevert(SapperCheckerNet.NotAssigned.selector);
        net.commit(F, keccak256("x"));
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NoRound.selector, F));
        net.finalize(F);

        vm.roll(1_001);
        vm.warp(block.timestamp + 40);
        vm.prank(makeAddr("anyone"));
        net.draw(F);
        SapperCheckerNet.Round memory r = net.round(F);
        assertEq(r.assigned.length, 3);
        assertEq(r.commitEnd, block.timestamp + net.commitWindow());
        assertEq(net.pendingRound(F).seedBlock, 0);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NothingToDraw.selector, F));
        net.draw(F);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.RoundExists.selector, F));
        gate.open(F, 3, new address[](0));
    }

    function testFuzz_theDrawDependsOnlyOnTheFindingAndTheSeedBlocksHash(bytes32 hash, uint8 wait, address caller)
        public
    {
        vm.assume(hash != 0);
        uint256 blocksLater = bound(wait, 1, 256);
        uint256 snapshot = vm.snapshotState();
        address[] memory next = _drawWith(F, hash);
        vm.revertToState(snapshot);

        gate.open(F, 3, new address[](0));
        vm.roll(block.number + 1);
        vm.setBlockhash(block.number - 1, hash);
        vm.roll(block.number + blocksLater - 1);
        vm.prank(caller);
        net.draw(F);
        assertEq(net.round(F).assigned, next);
    }

    function test_anotherSeedBlockHashDrawsOtherCheckers() public {
        uint256 different;
        address[] memory first = _drawWithFresh(F, keccak256("hash 0"));
        for (uint256 i = 1; i < 12; ++i) {
            address[] memory other = _drawWithFresh(F, keccak256(abi.encode("hash", i)));
            if (keccak256(abi.encode(other)) != keccak256(abi.encode(first))) ++different;
        }
        assertGt(different, 8);
    }

    function test_tryingFindingIdsNoLongerChoosesTheRound() public {
        (uint256 found, uint256 captured) = _grind(_localHashes);
        emit log_named_uint("rounds the search captures against a known seed", found);
        emit log_named_uint("of those, captured against the real seed", captured);
        // Against a known seed the search finds a captured round almost every time.
        assertGt(found, TRIALS * 3 / 4);
        // Against the real seed it holds the round about as often as chance does: 1 time in 15.
        assertLt(captured, TRIALS * 3 / 10);
    }

    function test_aSeedBlockThatAgedOutIsReplacedByTheCurrentOne() public {
        gate.open(F, 3, new address[](0));
        vm.roll(1_000 + 257);
        vm.expectEmit();
        emit RoundRequested(F, 1_257, false);
        net.draw(F);
        assertEq(net.round(F).assigned.length, 0);
        assertEq(net.pendingRound(F).seedBlock, 1_257);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.DrawNotReady.selector, uint64(1_257)));
        net.draw(F);
        vm.roll(1_258);
        net.draw(F);
        assertEq(net.round(F).assigned.length, 3);
    }

    function test_aPoolThatShrankBeforeTheDrawEndsTheRoundWithoutAMajority() public {
        for (uint256 i = 3; i < pool.length; ++i) {
            vm.prank(pool[i]);
            net.requestUnstake(MIN);
        }
        gate.open(F, 3, new address[](0));
        vm.prank(pool[0]);
        net.requestUnstake(1);
        vm.roll(block.number + 1);
        net.draw(F);

        SapperCheckerNet.Round memory r = net.round(F);
        assertTrue(r.finalized);
        assertFalse(r.confirmed);
        assertEq(r.assigned.length, 0);
        assertEq(gate.consensusCalls(F), 1);
        assertFalse(gate.confirmedOf(F));
        assertEq(net.consensusCheckers(F).length, 0);
        for (uint256 i; i < pool.length; ++i) {
            assertEq(net.checkerOf(pool[i]).openRounds, 0);
        }
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NothingToDraw.selector, F));
        net.draw(F);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.RoundExists.selector, F));
        gate.open(F, 3, new address[](0));
    }

    function test_aRestrictedRoundDrawsOnlySapperRunCheckers() public {
        for (uint256 i; i < 4; ++i) {
            net.setSapperRun(pool[i], true);
        }
        gate.setRestrict(true);
        for (uint256 k; k < 20; ++k) {
            bytes32 id = keccak256(abi.encode("restricted", k));
            address[] memory drawn = _drawWith(id, keccak256(abi.encode("seed", k)));
            assertTrue(net.restricted(id));
            for (uint256 i; i < drawn.length; ++i) {
                assertTrue(net.sapperRun(drawn[i]));
            }
        }

        gate.setRestrict(false);
        uint256 outside;
        for (uint256 k; k < 20; ++k) {
            address[] memory drawn = _drawWith(keccak256(abi.encode("open", k)), keccak256(abi.encode("seed", k)));
            for (uint256 i; i < drawn.length; ++i) {
                if (!net.sapperRun(drawn[i])) ++outside;
            }
        }
        assertGt(outside, 0);
    }

    function test_aRestrictedRoundNeedsEnoughSapperRunCheckers() public {
        net.setSapperRun(pool[0], true);
        net.setSapperRun(pool[1], true);
        gate.setRestrict(true);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NotEnoughCheckers.selector, 2, 3));
        gate.open(F, 3, new address[](0));

        net.setSapperRun(pool[2], true);
        gate.open(F, 3, new address[](0));
        // Losing the flag between the request and the draw leaves too few: nothing is decided.
        net.setSapperRun(pool[2], false);
        vm.roll(block.number + 1);
        net.draw(F);
        assertTrue(net.round(F).finalized);
        assertEq(net.round(F).assigned.length, 0);
    }

    function test_onlyTheOwnerFlagsSapperRunCheckers() public {
        vm.prank(pool[0]);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, pool[0]));
        net.setSapperRun(pool[0], true);
        net.setSapperRun(pool[0], true);
        assertTrue(net.sapperRun(pool[0]));
        net.setSapperRun(pool[0], false);
        assertFalse(net.sapperRun(pool[0]));
    }

    function test_aRestrictedFindingsVoteStaysWithSapperRunCheckers() public {
        for (uint256 i; i < 8; ++i) {
            net.setSapperRun(pool[i], true);
        }
        gate.setRestrict(true);
        address[] memory replayers = _drawWith(F, keccak256("replay"));

        assertTrue(gate.vote(F, Severity.High, Ruling.Lower, Severity.Low, new address[](0)));
        assertEq(net.voteRound(F).assigned.length, 0);
        assertEq(net.pendingVote(F).seedBlock, block.number);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.DrawNotReady.selector, uint64(block.number)));
        net.drawVote(F);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NoVote.selector, F));
        net.finalizeVote(F);

        vm.roll(block.number + 1);
        net.drawVote(F);
        address[] memory voters = net.voteRound(F).assigned;
        assertEq(voters.length, 5);
        for (uint256 i; i < voters.length; ++i) {
            assertTrue(net.sapperRun(voters[i]));
            for (uint256 j; j < replayers.length; ++j) {
                assertTrue(voters[i] != replayers[j]);
            }
        }

        // With five Sapper-run checkers, three replay and two are left: no vote can be requested.
        for (uint256 i = 5; i < 8; ++i) {
            net.setSapperRun(pool[i], false);
        }
        _drawWith(G, keccak256("replay"));
        assertFalse(gate.vote(G, Severity.High, Ruling.Lower, Severity.Low, new address[](0)));
        assertEq(net.pendingVote(G).seedBlock, 0);
    }

    function test_aVotePoolThatShrankClosesWithoutQuorum() public {
        _drawWith(F, keccak256("replay"));
        assertTrue(gate.vote(F, Severity.High, Ruling.Lower, Severity.Low, new address[](0)));
        address[] memory replayers = net.round(F).assigned;
        uint256 left;
        for (uint256 i; i < pool.length && left < 5; ++i) {
            bool replayed;
            for (uint256 j; j < replayers.length; ++j) {
                if (pool[i] == replayers[j]) replayed = true;
            }
            if (replayed) continue;
            vm.prank(pool[i]);
            net.requestUnstake(MIN);
            ++left;
        }
        vm.roll(block.number + 1);
        net.drawVote(F);

        assertTrue(net.voteRound(F).finalized);
        assertFalse(net.voteRound(F).quorum);
        (uint256 calls, bool quorum,,) = gate.voteCalls(F);
        assertEq(calls, 1);
        assertFalse(quorum);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.NothingToDraw.selector, F));
        net.drawVote(F);
    }

    function test_onAnOrbitChainTheSeedIsTheChainsOwnBlockHash() public {
        vm.etch(address(100), address(new MockArbSys()).code);
        MockArbSys arb = MockArbSys(address(100));
        arb.setNumber(11_800_000);

        // The parent chain's block number stands still while the chain's own blocks pass.
        gate.open(F, 3, new address[](0));
        assertEq(net.pendingRound(F).seedBlock, 11_800_000);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.DrawNotReady.selector, uint64(11_800_000)));
        net.draw(F);
        vm.roll(block.number + 5);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.DrawNotReady.selector, uint64(11_800_000)));
        net.draw(F);

        uint256 snapshot = vm.snapshotState();
        arb.seal(keccak256("orbit block a"));
        net.draw(F);
        address[] memory a = net.round(F).assigned;
        vm.revertToState(snapshot);
        vm.setBlockhash(block.number - 1, keccak256("parent chain noise"));
        arb.seal(keccak256("orbit block a"));
        net.draw(F);
        assertEq(net.round(F).assigned, a);

        // 256 of the chain's own blocks later the hash is gone, and the draw waits for a new seed.
        gate.open(G, 3, new address[](0));
        for (uint256 i; i < 258; ++i) {
            arb.seal(keccak256(abi.encode("later", i)));
        }
        net.draw(G);
        assertEq(net.round(G).assigned.length, 0);
        assertEq(net.pendingRound(G).seedBlock, arb.number());
        arb.seal(keccak256("fresh"));
        net.draw(G);
        assertEq(net.round(G).assigned.length, 3);
    }

    function test_aLocalChainThatOnlyAnswersTheBlockNumberSeedsFromItsOwnBlockhash() public {
        uint256 snapshot = vm.snapshotState();
        address[] memory expected = _drawWith(F, keccak256("local block"));
        vm.revertToState(snapshot);

        vm.etch(address(100), address(new NumberOnlyArbSys()).code);
        assertEq(_drawWith(F, keccak256("local block")), expected);
    }

    function _drawWithFresh(bytes32 id, bytes32 hash) internal returns (address[] memory drawn) {
        uint256 snapshot = vm.snapshotState();
        drawn = _drawWith(id, hash);
        vm.revertToState(snapshot);
    }
}
