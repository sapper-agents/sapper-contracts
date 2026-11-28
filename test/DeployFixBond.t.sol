// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {DeployFixBond} from "../script/DeployFixBond.s.sol";
import {SapperFixBond} from "../src/SapperFixBond.sol";

contract DeployFixBondTest is Fixture {
    // Forge shares one environment between suites running side by side, so SAPR_TOKEN names the same
    // address in every suite that sets it (see ElysiumFlow).
    address constant sapr = address(uint160(uint256(keccak256("sapper.test.sapr"))));
    address safe = makeAddr("safe");

    function setUp() public override {
        super.setUp();
        deployCodeTo("FixBondMocks.sol:MockSapr", sapr);
        vm.setEnv("SAPR_TOKEN", vm.toString(sapr));
        vm.setEnv("GATE", vm.toString(address(gate)));
        vm.setEnv("VERIFIER", vm.toString(keeper));
        vm.setEnv("TREASURY", vm.toString(treasury));
        vm.setEnv("OWNER", vm.toString(safe));
    }

    function test_deploysWiredToTheGateWithATwoStepOwner() public {
        DeployFixBond script = new DeployFixBond();
        SapperFixBond bond = script.run();

        assertEq(address(bond.token()), sapr);
        assertEq(address(bond.gate()), address(gate));
        assertEq(bond.verifier(), keeper);
        assertEq(bond.treasury(), treasury);
        assertEq(bond.pendingOwner(), safe);
        vm.prank(safe);
        bond.acceptOwnership();
        assertEq(bond.owner(), safe);

        string memory json = vm.readFile(
            string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".fix-bond.json")
        );
        assertEq(vm.parseJsonAddress(json, ".SapperFixBond"), address(bond));
        assertEq(vm.parseJsonAddress(json, ".saprToken"), sapr);
        assertEq(vm.parseJsonAddress(json, ".pendingOwner"), safe);
        (address token,, address verifier,,) =
            abi.decode(vm.parseJsonBytes(json, ".constructorArgs"), (address, address, address, address, address));
        assertEq(token, sapr);
        assertEq(verifier, keeper);
    }

    function test_refusesATokenThatIsNotEighteenDecimals() public {
        DeployFixBond script = new DeployFixBond();
        vm.expectRevert(abi.encodeWithSelector(DeployFixBond.BadToken.selector, address(usdg)));
        script.deploy(DeployFixBond.Config(address(usdg), address(gate), keeper, treasury, safe));
        vm.expectRevert(abi.encodeWithSelector(DeployFixBond.BadToken.selector, safe));
        script.deploy(DeployFixBond.Config(safe, address(gate), keeper, treasury, safe));
    }

    function test_refusesAnAddressThatIsNotAGate() public {
        DeployFixBond script = new DeployFixBond();
        vm.expectRevert(abi.encodeWithSelector(DeployFixBond.BadGate.selector, safe));
        script.deploy(DeployFixBond.Config(sapr, safe, keeper, treasury, safe));
    }
}
