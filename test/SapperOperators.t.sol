// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Fixture} from "./Fixture.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {ISapperBountyPot, Severity} from "../src/interfaces/ISapperBountyPot.sol";

abstract contract OperatorsFixture is Fixture {
    SapperOperators ops;
    address outsider;
    uint256 outsiderAgent;

    uint128 constant CRIT_BOND = 500e6;
    uint128 constant HIGH_BOND = 200e6;
    uint128 constant MED_BOND = 50e6;
    bytes32 constant BUNDLE = keccak256("bundle-1");

    function setUp() public virtual override {
        super.setUp();
        vm.startPrank(owner);
        ops = new SapperOperators(address(gate), owner);
        gate.setOperators(address(ops));
        gate.setBondTable(ISapperBountyPot.Table(CRIT_BOND, HIGH_BOND, MED_BOND, 0));
        vm.stopPrank();
        vm.prank(client);
        ops.setOpen(target, chain, true);
        (outsider, outsiderAgent) = _operator("outsider", MIN_STAKE);
        _fund(client, 30_000e6);
    }

    function _operator(string memory label, uint256 stake) internal returns (address op, uint256 id) {
        op = makeAddr(label);
        usdg.mint(op, stake);
        vm.startPrank(op);
        id = identity.register();
        identity.setApprovalForAll(address(gate), true);
        usdg.approve(address(ops), stake);
        ops.register(id, stake);
        vm.stopPrank();
    }

    function _bondAs(address op, bytes32 bundleHash, Severity claimed) internal returns (bytes32 id) {
        id = ops.findingIdOf(op, bundleHash);
        uint256 amount = gate.bondFor(claimed);
        usdg.mint(op, amount);
        vm.startPrank(op);
        usdg.approve(address(gate), amount);
        gate.postBond(id, claimed);
        vm.stopPrank();
    }

    function _claimAs(address op, bytes32 bundleHash, Severity claimed) internal returns (bytes32 id) {
        _bondAs(op, bundleHash, claimed);
        vm.prank(op);
        id = ops.claim(target, chain, uint64(block.number), bundleHash);
        _drawRound(id);
    }

    function _rateFor(bytes32 id, address op, Severity severity, bytes32 rootCause) internal {
        address[] memory workers = new address[](1);
        workers[0] = op;
        uint16[] memory bps = new uint16[](1);
        bps[0] = 10_000;
        vm.prank(keeper);
        gate.rate(id, severity, rootCause, workers, bps);
    }

    function _fail(bytes32 id) internal {
        _replay(id, false, RESULT);
    }
}

contract SapperOperatorsTest is OperatorsFixture {
    function test_readsItsSettingsFromTheGate() public view {
        assertEq(address(ops.gate()), address(gate));
        assertEq(address(ops.checkerNet()), address(net));
        assertEq(address(ops.stakeToken()), address(usdg));
        assertEq(address(ops.identity()), address(identity));
        assertEq(ops.minStake(), MIN_STAKE);
        assertEq(ops.slashBps(), 1_000);
        assertEq(ops.maxOpenClaims(), 4);
    }

    function test_registerNeedsAnOwnedAgentAndTheCheckerMinimum() public {
        address op = makeAddr("newcomer");
        usdg.mint(op, MIN_STAKE);
        vm.startPrank(op);
        usdg.approve(address(ops), MIN_STAKE);

        vm.expectRevert(abi.encodeWithSelector(SapperOperators.NotAgentOwner.selector, outsiderAgent));
        ops.register(outsiderAgent, MIN_STAKE);

        uint256 id = identity.register();
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.BelowMinimumStake.selector, MIN_STAKE - 1, MIN_STAKE));
        ops.register(id, MIN_STAKE - 1);

        ops.register(id, MIN_STAKE);
        vm.expectRevert(SapperOperators.AlreadyRegistered.selector);
        ops.register(id, MIN_STAKE);
        vm.stopPrank();

        SapperOperators.Operator memory o = ops.operatorOf(op);
        assertTrue(o.registered);
        assertEq(o.agentId, id);
        assertEq(o.stake, MIN_STAKE);
        assertEq(usdg.balanceOf(address(ops)), 2 * MIN_STAKE);
        assertEq(ops.totalStaked(), 2 * MIN_STAKE);
        assertEq(ops.operatorCount(), 2);
        assertEq(ops.operatorAt(1), op);
        assertTrue(ops.canClaim(op));
    }

    function test_theMinimumFollowsTheCheckerNet() public {
        vm.prank(owner);
        net.setMinStake(MIN_STAKE * 2);
        assertEq(ops.minStake(), MIN_STAKE * 2);
        assertFalse(ops.canClaim(outsider));
        _bondAs(outsider, BUNDLE, Severity.High);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.BelowMinimumStake.selector, MIN_STAKE, MIN_STAKE * 2));
        ops.claim(target, chain, 1, BUNDLE);
    }

    function test_onlyTheKeeperAndTheRegistryMayClaimAtTheGate() public {
        bytes32 id = _bondAs(outsider, BUNDLE, Severity.High);

        vm.prank(outsider);
        vm.expectRevert(SapperSettlementGate.NotKeeper.selector);
        gate.claim(id, target, chain, 1, BUNDLE, outsider, outsiderAgent, 0);
        _drawRound(id);

        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(SapperOperators.NotRegistered.selector);
        ops.claim(target, chain, 1, BUNDLE);

        vm.prank(outsider);
        assertEq(ops.claim(target, chain, 1, BUNDLE), id);
        assertEq(net.round(id).assigned.length, 0);
        assertFalse(net.restricted(id));
        _drawRound(id);
        SapperSettlementGate.Finding memory f = gate.finding(id);
        assertEq(f.breakerOperator, outsider);
        assertEq(f.agentId, outsiderAgent);
        assertEq(f.bundleHash, BUNDLE);
        assertEq(uint8(f.status), uint8(SapperSettlementGate.Status.Claimed));
        assertEq(pot.lockOf(id).amount, 2_500e6);

        address[] memory assigned = net.round(id).assigned;
        assertEq(assigned.length, 3);
        for (uint256 i; i < assigned.length; ++i) {
            assertTrue(assigned[i] != outsider);
        }
        SapperOperators.Operator memory o = ops.operatorOf(outsider);
        assertEq(o.openClaims, 1);
        assertEq(o.claims, 1);
        assertTrue(ops.claimOf(id).open);
        assertEq(ops.claimOf(id).operator, outsider);
    }

    function test_theOwnerOpensAndClosesTheBreakerSide() public {
        _bondAs(outsider, BUNDLE, Severity.High);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, outsider));
        gate.setOperators(outsider);

        vm.prank(owner);
        gate.setOperators(address(0));
        vm.prank(outsider);
        vm.expectRevert(SapperSettlementGate.NotKeeper.selector);
        ops.claim(target, chain, 1, BUNDLE);

        vm.prank(owner);
        gate.setOperators(address(ops));
        vm.prank(outsider);
        ops.claim(target, chain, 1, BUNDLE);
    }

    function test_aClaimNeedsTheOperatorsOwnBondScopeAndAnOpenGate() public {
        bytes32 id = ops.findingIdOf(outsider, BUNDLE);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.NoBond.selector, id, outsider));
        ops.claim(target, chain, 1, BUNDLE);

        _bondAs(outsider, BUNDLE, Severity.Critical);
        address other = makeAddr("unwatched");
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.NotOpen.selector, other, chain));
        ops.claim(other, chain, 1, BUNDLE);

        vm.prank(guardian);
        gate.setClaimsPaused(true);
        vm.prank(outsider);
        vm.expectRevert(SapperSettlementGate.ClaimsArePaused.selector);
        ops.claim(target, chain, 1, BUNDLE);

        vm.prank(guardian);
        gate.setClaimsPaused(false);
        vm.startPrank(outsider);
        ops.claim(target, chain, 1, BUNDLE);
        vm.expectRevert(abi.encodeWithSelector(SapperSettlementGate.FindingExists.selector, id));
        ops.claim(target, chain, 1, BUNDLE);
        vm.stopPrank();
    }

    function test_nobodyCanOccupyAnotherOperatorsFindingId() public {
        (address rival,) = _operator("rival", MIN_STAKE);
        bytes32 mine = ops.findingIdOf(outsider, BUNDLE);
        bytes32 theirs = ops.findingIdOf(rival, BUNDLE);
        assertTrue(mine != theirs);

        _claimAs(rival, BUNDLE, Severity.High);
        assertEq(uint8(gate.status(mine)), uint8(SapperSettlementGate.Status.None));
        _claimAs(outsider, BUNDLE, Severity.High);
        assertEq(gate.finding(mine).breakerOperator, outsider);
        assertEq(gate.finding(theirs).breakerOperator, rival);
    }

    function test_aConfirmedClaimPaysTheOperatorAndReturnsItsBond() public {
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.Critical);
        _replay(id, true, RESULT);
        _rateFor(id, outsider, Severity.Critical, ROOT_CAUSE);

        vm.expectRevert(abi.encodeWithSelector(SapperOperators.ClaimStillOpen.selector, id));
        ops.close(id);

        vm.warp(block.timestamp + 72 hours);
        pot.settle(id);
        assertEq(pot.earningsOf(outsider), 8_000e6);
        assertEq(gate.bondCredit(outsider), CRIT_BOND);
        assertEq(validation.getAgentValidations(outsiderAgent).length, 1);

        ops.close(id);
        SapperOperators.Operator memory o = ops.operatorOf(outsider);
        assertEq(o.openClaims, 0);
        assertEq(o.settled, 1);
        assertEq(o.slashes, 0);
        assertEq(o.stake, MIN_STAKE);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.ClaimNotOpen.selector, id));
        ops.close(id);

        vm.startPrank(outsider);
        pot.withdrawEarnings(8_000e6);
        gate.withdrawBondCredit(CRIT_BOND);
        vm.stopPrank();
        assertEq(usdg.balanceOf(outsider), 8_000e6 + CRIT_BOND);
    }

    function test_aFailedReplayCostsTheBondAndAShareOfStake() public {
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.High);
        _fail(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(gate.slashedBonds(), HIGH_BOND);
        assertEq(pot.unlockedBalance(client), 30_000e6);

        ops.close(id);
        SapperOperators.Operator memory o = ops.operatorOf(outsider);
        assertEq(o.stake, MIN_STAKE * 9 / 10);
        assertEq(o.slashes, 1);
        assertEq(o.settled, 0);
        assertEq(ops.slashed(), MIN_STAKE / 10);
        assertEq(ops.totalStaked(), MIN_STAKE * 9 / 10);
        assertFalse(ops.canClaim(outsider));

        _bondAs(outsider, keccak256("bundle-2"), Severity.Low);
        vm.prank(outsider);
        vm.expectRevert(
            abi.encodeWithSelector(SapperOperators.BelowMinimumStake.selector, MIN_STAKE * 9 / 10, MIN_STAKE)
        );
        ops.claim(target, chain, 1, keccak256("bundle-2"));

        usdg.mint(outsider, MIN_STAKE / 10);
        vm.startPrank(outsider);
        usdg.approve(address(ops), MIN_STAKE / 10);
        ops.addStake(MIN_STAKE / 10);
        ops.claim(target, chain, 1, keccak256("bundle-2"));
        vm.stopPrank();

        assertEq(ops.collectSlashed(), MIN_STAKE / 10);
        assertEq(usdg.balanceOf(treasury), MIN_STAKE / 10);
        assertEq(ops.slashed(), 0);
    }

    function test_aRoundWithoutAMajorityCostsNoStake() public {
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.High);
        vm.warp(block.timestamp + 36 minutes);
        net.finalize(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(gate.bondCredit(outsider), HIGH_BOND);

        ops.close(id);
        assertEq(ops.operatorOf(outsider).stake, MIN_STAKE);
        assertEq(ops.operatorOf(outsider).slashes, 0);
    }

    function test_theFirstClaimOnARootCauseWinsWhoeverMadeIt() public {
        bytes32 first = _claimAs(outsider, BUNDLE, Severity.Critical);
        bytes32 second = keccak256("keeper finding");
        _claim(second);
        _replay(first, true, RESULT);
        _replay(second, true, RESULT);

        _rateFor(first, outsider, Severity.Critical, ROOT_CAUSE);
        _rate(second, Severity.Critical, ROOT_CAUSE);
        assertEq(uint8(gate.status(first)), uint8(SapperSettlementGate.Status.Review));
        assertEq(uint8(gate.status(second)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(gate.rootCauseFinding(keccak256(abi.encode(client, target, chain, ROOT_CAUSE))), first);
        assertEq(gate.slashedBonds(), CRIT_BOND);
        assertEq(gate.bondOf(second, breaker).amount, 0);
    }

    function test_aDuplicateCostsTheBondButNoStake() public {
        bytes32 first = keccak256("keeper finding");
        _confirm(first);
        _rate(first, Severity.High, ROOT_CAUSE);

        uint256 slashedBefore = gate.slashedBonds();
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.High);
        _replay(id, true, RESULT);
        _rateFor(id, outsider, Severity.High, ROOT_CAUSE);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Rejected));
        assertEq(gate.slashedBonds() - slashedBefore, HIGH_BOND);

        ops.close(id);
        assertEq(ops.operatorOf(outsider).stake, MIN_STAKE);
        assertEq(ops.operatorOf(outsider).slashes, 0);
    }

    function test_anExpiredClaimClosesWithoutASlash() public {
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.High);
        _replay(id, true, RESULT);
        vm.warp(block.timestamp + 7 days + 1);
        pot.reclaimExpired(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Expired));
        ops.close(id);
        assertEq(ops.operatorOf(outsider).stake, MIN_STAKE);
        assertEq(gate.bondCredit(outsider), HIGH_BOND);
    }

    function test_openClaimsAreCapped() public {
        for (uint256 i; i < 4; ++i) {
            _claimAs(outsider, keccak256(abi.encode("bundle", i)), Severity.Low);
        }
        _bondAs(outsider, BUNDLE, Severity.Low);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.TooManyOpenClaims.selector, uint32(4)));
        ops.claim(target, chain, 1, BUNDLE);

        bytes32 done = ops.findingIdOf(outsider, keccak256(abi.encode("bundle", uint256(0))));
        _replay(done, true, RESULT);
        vm.warp(block.timestamp + 7 days + 1);
        pot.reclaimExpired(done);
        ops.close(done);
        vm.prank(outsider);
        ops.claim(target, chain, 1, BUNDLE);
    }

    function test_unregisteringWaitsForOpenClaimsAndTheCheckerCooldown() public {
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.High);
        vm.startPrank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.OpenClaims.selector, uint32(1)));
        ops.requestUnregister();
        vm.expectRevert(SapperOperators.NotUnregistering.selector);
        ops.unregister();
        vm.stopPrank();

        _replay(id, true, RESULT);
        _rateFor(id, outsider, Severity.High, ROOT_CAUSE);
        vm.warp(block.timestamp + 72 hours);
        pot.settle(id);
        ops.close(id);

        uint64 unlockAt = uint64(block.timestamp) + net.cooldown();
        vm.startPrank(outsider);
        ops.requestUnregister();
        assertEq(ops.operatorOf(outsider).unlockAt, unlockAt);
        assertFalse(ops.canClaim(outsider));
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.Unregistering.selector, unlockAt));
        ops.requestUnregister();
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.Unregistering.selector, unlockAt));
        ops.claim(target, chain, 1, keccak256("bundle-2"));
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.CooldownActive.selector, unlockAt));
        ops.unregister();

        ops.cancelUnregister();
        assertTrue(ops.canClaim(outsider));
        vm.expectRevert(SapperOperators.NotUnregistering.selector);
        ops.cancelUnregister();

        ops.requestUnregister();
        vm.warp(block.timestamp + net.cooldown());
        ops.unregister();
        vm.stopPrank();

        SapperOperators.Operator memory o = ops.operatorOf(outsider);
        assertFalse(o.registered);
        assertEq(o.stake, 0);
        assertEq(o.settled, 1);
        assertEq(usdg.balanceOf(outsider), MIN_STAKE);
        assertEq(ops.totalStaked(), 0);
        assertEq(usdg.balanceOf(address(ops)), 0);

        usdg.mint(outsider, MIN_STAKE);
        vm.startPrank(outsider);
        usdg.approve(address(ops), MIN_STAKE);
        ops.register(outsiderAgent, MIN_STAKE);
        vm.stopPrank();
        assertEq(ops.operatorCount(), 1);
        assertEq(ops.operatorOf(outsider).settled, 1);
    }

    function test_anOperatorThatGaveItsAgentAwayCannotClaim() public {
        _bondAs(outsider, BUNDLE, Severity.High);
        address buyer = makeAddr("buyer");
        vm.prank(outsider);
        identity.transferFrom(outsider, buyer, outsiderAgent);
        assertFalse(ops.canClaim(outsider));
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.NotAgentOwner.selector, outsiderAgent));
        ops.claim(target, chain, 1, BUNDLE);
        assertFalse(ops.canClaim(makeAddr("nobody")));
    }

    function test_stakeGuards() public {
        vm.prank(outsider);
        vm.expectRevert(SapperOperators.ZeroAmount.selector);
        ops.addStake(0);
        vm.prank(makeAddr("nobody"));
        vm.expectRevert(SapperOperators.NotRegistered.selector);
        ops.addStake(1);
        vm.prank(makeAddr("nobody"));
        vm.expectRevert(SapperOperators.NotRegistered.selector);
        ops.requestUnregister();
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.ClaimNotOpen.selector, bytes32(uint256(1))));
        ops.close(bytes32(uint256(1)));
        vm.expectRevert(SapperOperators.ZeroAddress.selector);
        new SapperOperators(address(0), owner);
    }

    function test_settingsAreBoundedAndOwnerOnly() public {
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, outsider));
        ops.setSlashBps(0);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, outsider));
        ops.setMaxOpenClaims(1);

        vm.startPrank(owner);
        vm.expectRevert(SapperOperators.BadConfig.selector);
        ops.setSlashBps(5_001);
        vm.expectRevert(SapperOperators.BadConfig.selector);
        ops.setMaxOpenClaims(0);
        ops.setSlashBps(5_000);
        ops.setMaxOpenClaims(1);
        vm.stopPrank();
        assertEq(ops.slashBps(), 5_000);
        assertEq(ops.maxOpenClaims(), 1);
    }

    function testFuzz_registerTakesExactlyTheStakeAboveTheMinimum(uint256 amount, uint256 minimum) public {
        minimum = bound(minimum, 1, 1e30);
        amount = bound(amount, 0, 1e30);
        vm.prank(owner);
        net.setMinStake(minimum);

        address op = makeAddr("fuzzed");
        usdg.mint(op, amount);
        vm.startPrank(op);
        uint256 id = identity.register();
        usdg.approve(address(ops), amount);
        if (amount < minimum) {
            vm.expectRevert(abi.encodeWithSelector(SapperOperators.BelowMinimumStake.selector, amount, minimum));
            ops.register(id, amount);
            vm.stopPrank();
            return;
        }
        ops.register(id, amount);
        vm.stopPrank();
        assertEq(ops.operatorOf(op).stake, amount);
        assertEq(usdg.balanceOf(op), 0);
        assertEq(usdg.balanceOf(address(ops)), ops.totalStaked());
    }

    function testFuzz_onlyTheKeeperAndTheRegistryReachTheGate(address caller, bytes32 bundleHash) public {
        vm.assume(caller != keeper && caller != address(ops) && caller != outsider);
        bytes32 id = _bondAs(outsider, bundleHash, Severity.High);

        vm.prank(caller);
        vm.expectRevert(SapperSettlementGate.NotKeeper.selector);
        gate.claim(id, target, chain, 1, bundleHash, outsider, outsiderAgent, 0);
        _drawRound(id);

        vm.prank(caller);
        vm.expectRevert(SapperOperators.NotRegistered.selector);
        ops.claim(target, chain, 1, bundleHash);

        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.None));
        vm.prank(outsider);
        assertEq(ops.claim(target, chain, 1, bundleHash), id);
        assertEq(gate.finding(id).breakerOperator, outsider);
    }

    function testFuzz_findingIdsBelongToOneOperator(address a, address b, bytes32 x, bytes32 y) public view {
        vm.assume(a != b || x != y);
        assertTrue(ops.findingIdOf(a, x) != ops.findingIdOf(b, y));
    }

    function testFuzz_slashedStakeIsConserved(uint256 stake, uint16 bps, uint8 failures) public {
        stake = bound(stake, MIN_STAKE, 1e24);
        bps = uint16(bound(bps, 0, 5_000));
        failures = uint8(bound(failures, 1, 6));
        vm.startPrank(owner);
        ops.setSlashBps(bps);
        ops.setMaxOpenClaims(8);
        net.setMinStake(1);
        vm.stopPrank();
        (address op,) = _operator("staker", stake);

        uint256 expected = stake;
        for (uint256 i; i < failures; ++i) {
            bytes32 id = _claimAs(op, keccak256(abi.encode("junk", i)), Severity.Low);
            _fail(id);
            ops.close(id);
            expected -= expected * bps / 10_000;
        }

        SapperOperators.Operator memory o = ops.operatorOf(op);
        assertEq(o.stake, expected);
        assertEq(o.slashes, failures);
        assertEq(ops.slashed(), stake - expected);
        assertEq(ops.totalStaked(), expected + MIN_STAKE);
        assertEq(usdg.balanceOf(address(ops)), ops.totalStaked() + ops.slashed());

        uint256 before = usdg.balanceOf(treasury);
        ops.collectSlashed();
        assertEq(usdg.balanceOf(treasury) - before, stake - expected);
        assertEq(usdg.balanceOf(address(ops)), ops.totalStaked());
    }
}

/// A target whose owner can change, to stand for a contract that moves to another client.
contract MovableTarget {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function give(address to) external {
        owner = to;
    }
}

contract SapperOperatorsOpenTest is OperatorsFixture {
    event OpenSet(address indexed target, uint64 indexed chainId, address indexed client, bool open);

    function _close() internal {
        vm.prank(client);
        ops.setOpen(target, chain, false);
    }

    function _keeperClaim(bytes32 id) internal returns (address[] memory) {
        _postBond(id, Severity.Low);
        vm.prank(keeper);
        gate.claim(id, target, chain, uint64(block.number), id, breaker, agentId, 0);
        return _drawRound(id);
    }

    function test_onlyTheContractsClientOpensIt() public {
        _close();
        assertFalse(ops.isOpen(target, chain));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(SapperOperators.NotClient.selector);
        ops.setOpen(target, chain, true);
        vm.prank(client);
        vm.expectRevert(SapperOperators.NotClient.selector);
        ops.setOpen(makeAddr("unwatched"), chain, true);

        vm.expectEmit();
        emit OpenSet(target, chain, client, true);
        vm.prank(client);
        ops.setOpen(target, chain, true);
        assertTrue(ops.isOpen(target, chain));
    }

    function test_aContractOptedInAgainStartsClosed() public {
        MovableTarget movable = new MovableTarget(client);
        vm.startPrank(client);
        scope.optIn(address(movable), chain, ROOT, disclosure, "");
        ops.setOpen(address(movable), chain, true);
        assertTrue(ops.isOpen(address(movable), chain));
        scope.optOut(address(movable), chain);
        assertFalse(ops.isOpen(address(movable), chain));

        // The same client registering it again decides again.
        vm.warp(block.timestamp + 1);
        scope.optIn(address(movable), chain, ROOT, disclosure, "");
        assertFalse(ops.isOpen(address(movable), chain));
        ops.setOpen(address(movable), chain, true);
        scope.optOut(address(movable), chain);
        movable.give(makeAddr("buyer"));
        vm.stopPrank();

        // So does a new owner.
        address buyer = makeAddr("buyer");
        vm.warp(block.timestamp + 1);
        vm.startPrank(buyer);
        scope.optIn(address(movable), chain, ROOT, buyer, "");
        assertFalse(ops.isOpen(address(movable), chain));
        vm.stopPrank();
        vm.prank(client);
        vm.expectRevert(SapperOperators.NotClient.selector);
        ops.setOpen(address(movable), chain, true);
    }

    function test_aClosedContractTakesNoOutsideClaimAndDrawsSapperRunCheckersOnly() public {
        _close();
        // An outside checker at the weight cap, which an open draw would seat most of the time.
        address outside = makeAddr("outside checker");
        usdg.mint(outside, CHECKER_STAKE);
        vm.startPrank(outside);
        usdg.approve(address(net), CHECKER_STAKE);
        net.stake(CHECKER_STAKE);
        vm.stopPrank();

        _bondAs(outsider, BUNDLE, Severity.High);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.NotOpen.selector, target, chain));
        ops.claim(target, chain, 1, BUNDLE);

        for (uint256 k; k < 12; ++k) {
            bytes32 id = keccak256(abi.encode("closed", k));
            address[] memory drawn = _keeperClaim(id);
            assertTrue(net.restricted(id));
            assertEq(drawn.length, 3);
            for (uint256 i; i < drawn.length; ++i) {
                assertTrue(drawn[i] != outside);
                assertTrue(net.sapperRun(drawn[i]));
            }
        }

        // Opened, the same keeper claim draws from every staked checker.
        vm.prank(client);
        ops.setOpen(target, chain, true);
        uint256 seated;
        for (uint256 k; k < 12; ++k) {
            bytes32 id = keccak256(abi.encode("open", k));
            address[] memory drawn = _keeperClaim(id);
            assertFalse(net.restricted(id));
            for (uint256 i; i < drawn.length; ++i) {
                if (drawn[i] == outside) ++seated;
            }
        }
        assertGt(seated, 0);
    }

    function test_withNoRegistryEveryContractIsClosed() public {
        vm.prank(owner);
        gate.setOperators(address(0));
        bytes32 id = keccak256("no registry");
        _keeperClaim(id);
        assertTrue(ops.isOpen(target, chain));
        assertTrue(net.restricted(id));
    }

    function test_closingAfterAClaimLeavesItsRoundAsRequested() public {
        _bondAs(outsider, BUNDLE, Severity.High);
        vm.prank(outsider);
        bytes32 id = ops.claim(target, chain, 1, BUNDLE);
        _close();
        assertFalse(net.restricted(id));
        assertEq(_drawRound(id).length, 3);

        _bondAs(outsider, keccak256("bundle-2"), Severity.High);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(SapperOperators.NotOpen.selector, target, chain));
        ops.claim(target, chain, 1, keccak256("bundle-2"));
    }

    function test_aRoundNobodyDrewNeverHoldsAWithdrawalOrARefund() public {
        bytes32 id = _bondAs(outsider, BUNDLE, Severity.Critical);
        vm.prank(outsider);
        ops.claim(target, chain, 1, BUNDLE);
        assertEq(pot.lockOf(id).amount, 10_000e6);

        vm.prank(client);
        pot.withdraw(20_000e6);
        assertEq(usdg.balanceOf(client), 20_000e6);

        vm.warp(block.timestamp + 7 days + 1);
        pot.reclaimExpired(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Expired));
        assertEq(pot.unlockedBalance(client), 10_000e6);
        assertEq(gate.bondCredit(outsider), CRIT_BOND);
        ops.close(id);
        assertEq(ops.operatorOf(outsider).stake, MIN_STAKE);

        // A draw this late still runs and closes without touching the refund.
        address[] memory drawn = _drawRound(id);
        assertEq(drawn.length, 3);
        vm.warp(block.timestamp + 36 minutes);
        net.finalize(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Expired));
        assertEq(pot.unlockedBalance(client), 10_000e6);
    }

    function test_aVoteNobodyDrewNeverHoldsARefund() public {
        for (uint256 i; i < 5; ++i) {
            _stake(string.concat("voter", vm.toString(i)), CHECKER_STAKE);
        }
        bytes32 id = _claimAs(outsider, BUNDLE, Severity.Critical);
        _replay(id, true, RESULT);
        _rateFor(id, outsider, Severity.Critical, ROOT_CAUSE);
        vm.prank(client);
        gate.dispute(id, Severity.High, 0, EVIDENCE);
        assertEq(uint8(gate.disputeOf(id).stage), uint8(SapperSettlementGate.DisputeStage.Voting));
        assertEq(net.voteRound(id).assigned.length, 0);

        vm.prank(client);
        pot.withdraw(20_000e6);
        vm.warp(block.timestamp + 72 hours + 14 days + 1);
        pot.reclaimExpired(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Expired));
        assertEq(pot.unlockedBalance(client), 10_000e6);

        _drawVote(id);
        vm.warp(block.timestamp + 36 minutes);
        net.finalizeVote(id);
        assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Expired));
    }
}

