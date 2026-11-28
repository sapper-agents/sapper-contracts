// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Fixture} from "./Fixture.sol";
import {DeployFixBond} from "../script/DeployFixBond.s.sol";
import {SapperFixBond} from "../src/SapperFixBond.sol";
import {ScriptEnv, PrefixedFixBond} from "./ScriptEnv.sol";

contract DeployFixBondTest is Fixture, ScriptEnv {
    string constant DIR = "deploy-fix-bond";
    address constant sapr = address(uint160(uint256(keccak256("sapper.test.sapr"))));
    address safe = makeAddr("safe");
    string p;

    function setUp() public override {
        super.setUp();
        deployCodeTo("FixBondMocks.sol:MockSapr", sapr);
        p = _isolated(DIR);
        _setEnv(p, "SAPR_TOKEN", vm.toString(sapr));
        _setEnv(p, "GATE", vm.toString(address(gate)));
        _setEnv(p, "VERIFIER", vm.toString(keeper));
        _setEnv(p, "TREASURY", vm.toString(treasury));
        _setEnv(p, "OWNER", vm.toString(safe));
    }

    function test_deploysWiredToTheGateWithATwoStepOwner() public {
        DeployFixBond script = new PrefixedFixBond(p);
        SapperFixBond bond = script.run();

        assertEq(address(bond.token()), sapr);
        assertEq(address(bond.gate()), address(gate));
        assertEq(bond.verifier(), keeper);
        assertEq(bond.treasury(), treasury);
        assertEq(bond.pendingOwner(), safe);
        vm.prank(safe);
        bond.acceptOwnership();
        assertEq(bond.owner(), safe);

        string memory json = _readDeployment(DIR, string.concat(vm.toString(block.chainid), ".fix-bond.json"));
        assertEq(vm.parseJsonAddress(json, ".SapperFixBond"), address(bond));
        assertEq(vm.parseJsonAddress(json, ".saprToken"), sapr);
        assertEq(vm.parseJsonAddress(json, ".pendingOwner"), safe);
        (address token,, address verifier,,) =
            abi.decode(vm.parseJsonBytes(json, ".constructorArgs"), (address, address, address, address, address));
        assertEq(token, sapr);
        assertEq(verifier, keeper);
    }

    function test_refusesATokenThatIsNotEighteenDecimals() public {
        DeployFixBond script = new PrefixedFixBond(p);
        vm.expectRevert(abi.encodeWithSelector(DeployFixBond.WrongDecimals.selector, address(usdg), 6, 18));
        script.deploy(DeployFixBond.Config(address(usdg), address(gate), keeper, treasury, safe));
        vm.expectRevert(abi.encodeWithSelector(DeployFixBond.BadToken.selector, safe));
        script.deploy(DeployFixBond.Config(safe, address(gate), keeper, treasury, safe));
    }

    function test_refusesAnAddressThatIsNotAGate() public {
        DeployFixBond script = new PrefixedFixBond(p);
        vm.expectRevert(abi.encodeWithSelector(DeployFixBond.BadGate.selector, safe));
        script.deploy(DeployFixBond.Config(sapr, safe, keeper, treasury, safe));
    }
}
