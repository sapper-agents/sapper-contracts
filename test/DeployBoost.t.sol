// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {ScriptEnv, PrefixedBoost} from "./ScriptEnv.sol";
import {DeployBoost} from "../script/DeployBoost.s.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {ISapperFindings} from "../src/interfaces/ISapperFindings.sol";
import {MockSapr, MockFindings} from "./mocks/BoostMocks.sol";

contract ShiftedGate {
    function finding(bytes32) external pure returns (uint256, uint256) {
        return (1, 2);
    }
}

/// Answers the reads SapperBoost makes, through a real gate, and nothing about its limits.
contract LimitlessGate {
    ISapperFindings immutable gate;

    constructor(ISapperFindings gate_) {
        gate = gate_;
    }

    function finding(bytes32 findingId) external view returns (ISapperFindings.Finding memory) {
        return gate.finding(findingId);
    }

    function scope() external view returns (address) {
        return gate.scope();
    }
}

/// The script's `deploy` is called with its arguments. Tests run side by side, so each one that deploys writes
/// to a directory of its own.
contract DeployBoostTest is Fixture, ScriptEnv {
    MockSapr sapr;
    DeployBoost script;

    function setUp() public override {
        super.setUp();
        sapr = new MockSapr();
        script = new PrefixedBoost(_isolated("deploy-boost"));
    }

    function test_deploysAgainstTheRealGate() public {
        script = new PrefixedBoost(_isolated("deploy-boost/real-gate"));
        SapperBoost boost = script.deploy(address(sapr), address(gate), 7 days, 3 days, 120 days);
        assertEq(address(boost.token()), address(sapr));
        assertEq(address(boost.gate()), address(gate));
        assertEq(address(boost.scope()), address(scope));
        assertEq(boost.notice(), 7 days);
        assertEq(boost.exitWindow(), 3 days);
        assertEq(boost.maxOpen(), 120 days);

        string memory json = _readDeployment("deploy-boost/real-gate", "31337.boost.json");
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
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.WrongDecimals.selector, address(usdg), 6, 18));
        script.deploy(address(usdg), address(gate), 7 days, 3 days, 120 days);
        address empty = makeAddr("no code");
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.BadToken.selector, empty));
        script.deploy(empty, address(gate), 7 days, 3 days, 120 days);
    }

    /// A checkpoint older than maxOpen can be released before the gate's longest path to settlement.
    function test_refusesAMaxOpenShorterThanTheGatesLongestSettlement() public {
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.MaxOpenTooShort.selector, 119 days, 120 days));
        script.deploy(address(sapr), address(gate), 7 days, 3 days, 119 days);

        address limitless = address(new LimitlessGate(ISapperFindings(address(gate))));
        vm.expectRevert(abi.encodeWithSelector(DeployBoost.MaxOpenTooShort.selector, 30 days, 120 days));
        script.deploy(address(sapr), limitless, 7 days, 3 days, 30 days);
        assertEq(script.deploy(address(sapr), limitless, 7 days, 3 days, 120 days).maxOpen(), 120 days);
    }
}
