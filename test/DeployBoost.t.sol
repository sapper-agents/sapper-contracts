// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {DeployBoost} from "../script/DeployBoost.s.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {MockSapr, MockFindings} from "./mocks/BoostMocks.sol";

contract ShiftedGate {
    function finding(bytes32) external pure returns (uint256, uint256) {
        return (1, 2);
    }
}

/// The script's `deploy` is called with its arguments. Environment variables belong to the whole
/// test process, so tests that set them differently would race each other.
contract DeployBoostTest is Fixture {
    MockSapr sapr;
    DeployBoost script;

    function setUp() public override {
        super.setUp();
        sapr = new MockSapr();
        script = new DeployBoost();
    }

    function test_deploysAgainstTheRealGate() public {
        SapperBoost boost = script.deploy(address(sapr), address(gate), 7 days, 3 days, 120 days);
        assertEq(address(boost.token()), address(sapr));
        assertEq(address(boost.gate()), address(gate));
        assertEq(address(boost.scope()), address(scope));
        assertEq(boost.notice(), 7 days);
        assertEq(boost.exitWindow(), 3 days);
        assertEq(boost.maxOpen(), 120 days);

        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/deployments/31337.boost.json"));
        assertEq(vm.parseJsonAddress(json, ".SapperBoost"), address(boost));
        assertEq(vm.parseJsonAddress(json, ".gate"), address(gate));
    }

    function test_refusesAGateItCannotRead() public {
        address shifted = address(new ShiftedGate());
        vm.expectRevert();
        script.deploy(address(sapr), shifted, 7 days, 3 days, 120 days);

        // Answers like a gate but names no scope registry.
        address scopeless = address(new MockFindings());
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.BadGate.selector, scopeless));
        script.deploy(address(sapr), scopeless, 7 days, 3 days, 120 days);

        address empty = makeAddr("no code");
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.BadGate.selector, empty));
        script.deploy(address(sapr), empty, 7 days, 3 days, 120 days);
    }

    function test_refusesATokenThatIsNot18Decimals() public {
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.BadToken.selector, address(usdg)));
        script.deploy(address(usdg), address(gate), 7 days, 3 days, 120 days);
    }
}
