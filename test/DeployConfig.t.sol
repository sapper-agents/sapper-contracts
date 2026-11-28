// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {MockUSDG} from "./mocks/Mocks.sol";

/// The generic deploy with its settings handed in. Forge shares one environment between suites
/// running side by side, and Deploy.t.sol sets these variables for its own deploys.
contract ConfiguredDeploy is Deploy {
    Config private _c;

    constructor(Config memory c) {
        _c = c;
    }

    function _config() internal view override returns (Config memory) {
        return _c;
    }
}

contract DeployConfigTest is Test {
    address safe = makeAddr("safe");
    MockUSDG usdg;

    function setUp() public {
        usdg = new MockUSDG();
        usdg.mint(address(this), 1_000_000_000e6);
    }

    function _base() internal returns (Deploy.Config memory c) {
        c.settlementToken = address(usdg);
        c.treasury = makeAddr("treasury");
        c.keeper = makeAddr("keeper");
        c.guardian = makeAddr("guardian");
        c.resolver = makeAddr("resolver");
        c.stakeToken = address(usdg);
        c.minStake = 100e6;
        c.owner = safe;
        c.operatorSlashBps = 1_000;
        c.operatorMaxOpenClaims = 4;
    }

    function test_aRegistryTheDeployCreatesIsOwnedByTheOwnerOfEverythingElse() public {
        Deploy.Deployment memory d = new ConfiguredDeploy(_base()).deploy("registry-test");
        assertTrue(d.identityImplementation != address(0));
        assertEq(OwnableUpgradeable(d.identity).owner(), safe);
        assertEq(SapperSettlementGate(d.gate).pendingOwner(), safe);
        assertEq(IdentityRegistryUpgradeable(d.identity).ownerOf(0), d.deployer);

        // The upgrade key is the owner's alone.
        address next = address(new IdentityRegistryUpgradeable());
        vm.prank(d.deployer);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, d.deployer));
        UUPSUpgradeable(d.identity).upgradeToAndCall(next, "");
        vm.prank(safe);
        UUPSUpgradeable(d.identity).upgradeToAndCall(next, "");
    }

    function test_withoutAnOwnerTheDeployerKeepsTheRegistryWithEverythingElse() public {
        Deploy.Config memory c = _base();
        c.owner = address(0);
        Deploy.Deployment memory d = new ConfiguredDeploy(c).deploy("registry-deployer-test");
        assertEq(OwnableUpgradeable(d.identity).owner(), d.deployer);
        assertEq(SapperSettlementGate(d.gate).owner(), d.deployer);
    }
}
