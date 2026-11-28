// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {HardhatMinimalUUPS} from "../vendor/erc-8004/HardhatMinimalUUPS.sol";
import {Fixture} from "./Fixture.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperValidationRegistry} from "../src/SapperValidationRegistry.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";

/// A call with too little gas reverts rather than completing without the steps the gate only tries:
/// the validation post on settle. Otherwise anyone settling, or a gas estimate that stops at the
/// first limit that succeeds, would skip it for good.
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
