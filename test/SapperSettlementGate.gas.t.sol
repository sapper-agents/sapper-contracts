// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {HardhatMinimalUUPS} from "../vendor/erc-8004/HardhatMinimalUUPS.sol";
import {Fixture} from "./Fixture.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperValidationRegistry} from "../src/SapperValidationRegistry.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {MockSapr} from "./mocks/Mocks.sol";

/// A call with too little gas reverts rather than completing without the steps the gate only tries:
/// the validation post on settle and the boost checkpoint on claim. Otherwise anyone settling, or a
/// gas estimate that stops at the first limit that succeeds, would skip them.
contract SettlementGateGasTest is Fixture {
    bytes32 constant F = keccak256("starved");

    function _cool() internal {
        vm.cool(address(pot));
        vm.cool(address(gate));
        vm.cool(address(net));
        vm.cool(address(usdg));
        vm.cool(address(validation));
        vm.cool(address(identity));
    }

    function _settleable() internal {
        _fund(client, 10_000e6);
        _confirm(F);
        _rate(F, Severity.Critical, ROOT_CAUSE);
        vm.warp(block.timestamp + gate.reviewWindow());
        vm.prank(owner);
        gate.setValidationBaseURI("https://sapperagents.com/findings/");
    }

    function test_aFullyGassedSettlePostsTheValidation() public {
        _settleable();
        _cool();
        pot.settle(F);
        assertTrue(gate.validationRequestOf(F) != 0);
        assertEq(validation.getAgentValidations(agentId).length, 1);
    }

    function test_noGasLimitSettlesWithoutTheValidationPost() public {
        _settleable();
        bytes memory data = abi.encodeCall(SapperBountyPot.settle, (F));
        bytes32 floorError =
            keccak256(abi.encodeWithSelector(SapperSettlementGate.NotEnoughGas.selector, gate.VALIDATION_GAS_FLOOR()));
        bool floorHit;
        bool settled;
        for (uint256 g = 100_000; g < 700_000; g += 500) {
            uint256 snap = vm.snapshotState();
            _cool();
            (bool ok, bytes memory ret) = address(pot).call{gas: g}(data);
            if (ok) {
                assertTrue(gate.validationRequestOf(F) != 0, "settled without the validation post");
                settled = true;
            } else if (keccak256(ret) == floorError) {
                floorHit = true;
            }
            vm.revertToState(snap);
        }
        assertTrue(floorHit);
        assertTrue(settled);
    }

    /// The floor is sized against the reference registry, which costs more than the mock above:
    /// an agent's first request, every slot cold, with a URI of the length the gate builds.
    function test_theValidationFloorForwardsOneAndAHalfTimesWhatTheReferenceRegistryNeeds() public {
        address registry = address(
            new ERC1967Proxy(
                address(new HardhatMinimalUUPS()), abi.encodeCall(HardhatMinimalUUPS.initialize, (address(0)))
            )
        );
        UUPSUpgradeable(registry)
            .upgradeToAndCall(
                address(new IdentityRegistryUpgradeable()), abi.encodeCall(IdentityRegistryUpgradeable.initialize, ())
            );
        vm.startPrank(breaker);
        IdentityRegistryUpgradeable(registry).register();
        uint256 agent = IdentityRegistryUpgradeable(registry).register();
        IdentityRegistryUpgradeable(registry).setApprovalForAll(address(gate), true);
        vm.stopPrank();
        SapperValidationRegistry reference_ = new SapperValidationRegistry(registry);
        string memory uri = string.concat("https://sapperagents.com/findings/", vm.toString(F));

        vm.cool(address(reference_));
        vm.cool(registry);
        vm.prank(address(gate));
        uint256 g = gasleft();
        reference_.validationRequest(address(gate), agent, uri, keccak256("request"));
        uint256 used = g - gasleft();

        // What the callee is left with when the gate holds exactly the floor, less the call's own cost.
        uint256 forwarded = (gate.VALIDATION_GAS_FLOOR() - 10_000) * 63 / 64;
        assertGt(forwarded, used * 3 / 2);
    }
}

contract BoostCheckpointGasTest is Fixture {
    MockSapr sapr;
    SapperBoost boost;
    address booster = makeAddr("booster");

    function setUp() public override {
        super.setUp();
        sapr = new MockSapr();
        boost = new SapperBoost(address(sapr), address(gate), 7 days, 3 days, 120 days);
        sapr.transfer(booster, 1_000e18);
        vm.prank(booster);
        sapr.approve(address(boost), type(uint256).max);
        _fund(client, 1_000_000e6);
    }

    function _boost() internal {
        vm.prank(booster);
        boost.boost(target, chain, 1e18);
    }

    function _claimData(bytes32 id) internal view returns (bytes memory) {
        return abi.encodeCall(
            SapperSettlementGate.claim,
            (id, target, chain, uint64(block.number), keccak256(abi.encode("bundle", id)), breaker, agentId, uint8(0))
        );
    }

    function _cool() internal {
        vm.cool(address(gate));
        vm.cool(address(net));
        vm.cool(address(pot));
        vm.cool(address(boost));
        vm.cool(address(scope));
    }

    function test_aFullyGassedClaimCheckpointsTheBoost() public {
        vm.prank(owner);
        gate.setBoost(address(boost));
        _boost();
        bytes32 id = keccak256("f");
        _postBond(id, Severity.Critical);
        _cool();
        vm.prank(keeper);
        (bool ok,) = address(gate).call(_claimData(id));
        assertTrue(ok);
        assertEq(uint8(boost.checkpointOf(id).state), uint8(SapperBoost.State.Open));
        assertEq(boost.atStake(id), 1e18);
    }

    function test_noGasLimitClaimsWithoutTheBoostCheckpoint() public {
        vm.prank(owner);
        gate.setBoost(address(boost));
        _boost();
        bytes32 id = keccak256("f");
        _postBond(id, Severity.Critical);
        bytes memory data = _claimData(id);
        bytes32 floorError =
            keccak256(abi.encodeWithSelector(SapperSettlementGate.NotEnoughGas.selector, gate.BOOST_GAS_FLOOR()));
        bool floorHit;
        bool claimed;
        for (uint256 g = 200_000; g < 1_500_000; g += 1_000) {
            uint256 snap = vm.snapshotState();
            _cool();
            vm.prank(keeper);
            (bool ok, bytes memory ret) = address(gate).call{gas: g}(data);
            if (ok) {
                assertEq(uint8(gate.status(id)), uint8(SapperSettlementGate.Status.Claimed));
                assertEq(
                    uint8(boost.checkpointOf(id).state), uint8(SapperBoost.State.Open), "claimed without the checkpoint"
                );
                claimed = true;
            } else if (keccak256(ret) == floorError) {
                floorHit = true;
            }
            vm.revertToState(snap);
        }
        assertTrue(floorHit);
        assertTrue(claimed);
    }

    /// Every claim made after a fresh boost leaves one more round held while its finding is open,
    /// and each one adds to the next checkpoint's cost. The floor covers fifty held at once.
    function test_theBoostFloorForwardsEnoughForFiftyHeldRounds() public {
        uint256 used;
        for (uint256 i; i < 50; ++i) {
            _boost();
            bytes32 id = keccak256(abi.encode("held", i));
            _claim(id);
            _cool();
            uint256 g = gasleft();
            boost.checkpoint(id);
            used = g - gasleft();
        }
        (, uint256 rounds, uint256 heldUpTo) = boost.poolOf(target, chain);
        assertEq(rounds, 51);
        assertEq(heldUpTo, 50);

        uint256 forwarded = (gate.BOOST_GAS_FLOOR() - 10_000) * 63 / 64;
        assertGt(forwarded, used);
    }
}
