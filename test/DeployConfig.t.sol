// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {Settings} from "../script/Settings.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {MockUSDG} from "./mocks/Mocks.sol";
import {ScriptEnv, Prefixed} from "./ScriptEnv.sol";

/// The generic deploy with its settings handed in rather than read from the environment.
contract ConfiguredDeploy is Deploy, Prefixed {
    Config private _c;

    constructor(Config memory c, string memory prefix) Prefixed(prefix) {
        _c = c;
    }

    function _config(address) internal view override returns (Config memory) {
        return _c;
    }

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }
}

contract DeployConfigTest is ScriptEnv {
    address safe = makeAddr("safe");
    MockUSDG usdg;
    string p;

    function setUp() public {
        p = _isolated("deploy-config");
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
        c.ratingWindow = 7 days;
        c.resolverWindow = 3 days;
        c.operatorSlashBps = 1_000;
        c.operatorMaxOpenClaims = 4;
    }

    function test_aRegistryTheDeployCreatesIsOwnedByTheOwnerOfEverythingElse() public {
        Deploy.Deployment memory d = new ConfiguredDeploy(_base(), p).deploy("registry-test");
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
        Deploy.Deployment memory d = new ConfiguredDeploy(c, p).deploy("registry-deployer-test");
        assertEq(OwnableUpgradeable(d.identity).owner(), d.deployer);
        assertEq(SapperSettlementGate(d.gate).owner(), d.deployer);
    }

    /// Cast down unchecked, these would become 4,464 bps and a one-second window, both of which the contracts accept.
    function test_anOversizedSettingStopsTheDeployInsteadOfBeingTruncated() public {
        Deploy.Config memory c = _base();
        c.operatorSlashBps = 70_000;
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.OutOfRange.selector, "OPERATOR_SLASH_BPS", 70_000, 5_000));
        script.deploy("params-test");

        c = _base();
        c.ratingWindow = uint256(type(uint64).max) + 2;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(
            abi.encodeWithSelector(Deploy.OutOfRange.selector, "RATING_WINDOW", uint256(type(uint64).max) + 2, 30 days)
        );
        script.deploy("params-test");

        c = _base();
        c.resolverWindow = uint256(type(uint64).max) + 1;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(
            abi.encodeWithSelector(
                Deploy.OutOfRange.selector, "RESOLVER_WINDOW", uint256(type(uint64).max) + 1, 14 days
            )
        );
        script.deploy("params-test");

        c = _base();
        c.operatorMaxOpenClaims = uint256(type(uint32).max) + 5;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(
            abi.encodeWithSelector(
                Deploy.OutOfRange.selector, "OPERATOR_MAX_OPEN_CLAIMS", uint256(type(uint32).max) + 5, type(uint32).max
            )
        );
        script.deploy("params-test");
    }

    /// The setters would refuse these with a bare BadConfig once the contracts were already deployed.
    function test_aSettingPastItsSettersBoundNamesItselfBeforeTheDeploy() public {
        Deploy.Config memory c = _base();
        c.operatorSlashBps = 5_001;
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.OutOfRange.selector, "OPERATOR_SLASH_BPS", 5_001, 5_000));
        script.deploy("params-test");

        c = _base();
        c.ratingWindow = 30 days + 1;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.OutOfRange.selector, "RATING_WINDOW", 30 days + 1, 30 days));
        script.deploy("params-test");

        c = _base();
        c.resolverWindow = 14 days + 1;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.OutOfRange.selector, "RESOLVER_WINDOW", 14 days + 1, 14 days));
        script.deploy("params-test");

        c = _base();
        c.resolverWindow = 0;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.BelowMinimum.selector, "RESOLVER_WINDOW", 0, 1));
        script.deploy("params-test");

        c = _base();
        c.operatorMaxOpenClaims = 0;
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.BelowMinimum.selector, "OPERATOR_MAX_OPEN_CLAIMS", 0, 1));
        script.deploy("params-test");
    }

    function test_aZeroKeeperOrTreasuryIsNamed() public {
        Deploy.Config memory c = _base();
        c.keeper = address(0);
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.ZeroSetting.selector, "KEEPER"));
        script.deploy("params-test");

        c = _base();
        c.treasury = address(0);
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.ZeroSetting.selector, "TREASURY"));
        script.deploy("params-test");
    }

    /// The script mirrors these because it checks settings before the contracts exist.
    function test_theMirroredBoundsAndDefaultsMatchTheContracts() public {
        Deploy.Config memory c = _base();
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        Deploy.Deployment memory d = script.deploy("params-test");
        SapperSettlementGate gate = SapperSettlementGate(d.gate);
        assertEq(script.MAX_RATING_WINDOW(), gate.MAX_RATING_WINDOW());
        assertEq(script.MAX_RESOLVER_WINDOW(), gate.MAX_RESOLVER_WINDOW());
        assertEq(script.MAX_SLASH_BPS(), SapperOperators(d.operators).MAX_SLASH_BPS());
        assertEq(script.MAX_CHECKER_WINDOW(), SapperCheckerNet(d.checkerNet).MAX_WINDOW());
        assertEq(script.DEFAULT_RATING_WINDOW(), gate.ratingWindow());
        assertEq(script.DEFAULT_RESOLVER_WINDOW(), gate.resolverWindow());
    }

    function test_settingsAtTheirLimitsDeployExactly() public {
        Deploy.Config memory c = _base();
        c.ratingWindow = 30 days;
        c.resolverWindow = 14 days;
        c.operatorSlashBps = 5_000;
        c.operatorMaxOpenClaims = type(uint32).max;
        Deploy.Deployment memory d = new ConfiguredDeploy(c, p).deploy("params-test");
        assertEq(SapperSettlementGate(d.gate).ratingWindow(), 30 days);
        assertEq(SapperSettlementGate(d.gate).resolverWindow(), 14 days);
        assertEq(SapperOperators(d.operators).slashBps(), 5_000);
        assertEq(SapperOperators(d.operators).maxOpenClaims(), type(uint32).max);
    }

    function test_aStakeTokenOtherThanTheStablecoinNeedsItsOwnMinimum() public {
        MockUSDG sapr = new MockUSDG();
        sapr.mint(address(this), 1_000_000e6);
        Deploy.Config memory c = _base();
        c.stakeToken = address(sapr);
        c.minStake = 0;
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(Deploy.MinStakeRequired.selector);
        script.deploy("params-test");
    }

    /// Claim bonds are shares of the stake token's supply, so a token with none would bond nothing.
    function test_aStakeTokenWithoutASupplyIsRefused() public {
        Deploy.Config memory c = _base();
        c.stakeToken = address(new MockUSDG());
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.EmptyStakeToken.selector, c.stakeToken));
        script.deploy("params-test");

        c.stakeToken = makeAddr("not a token");
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.EmptyStakeToken.selector, c.stakeToken));
        script.deploy("params-test");
    }

    function test_refusesARepeatedOrZeroSapperChecker() public {
        Deploy.Config memory c = _base();
        c.sapperCheckers = new address[](3);
        c.sapperCheckers[0] = makeAddr("checker0");
        c.sapperCheckers[1] = makeAddr("checker1");
        c.sapperCheckers[2] = makeAddr("checker0");
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.DuplicateSapperChecker.selector, makeAddr("checker0")));
        script.deploy("params-test");

        c.sapperCheckers[2] = address(0);
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(Deploy.ZeroSapperChecker.selector);
        script.deploy("params-test");

        c.sapperCheckers[2] = makeAddr("checker2");
        Deploy.Deployment memory d = new ConfiguredDeploy(c, p).deploy("params-test");
        for (uint256 i; i < 3; ++i) {
            assertTrue(SapperCheckerNet(d.checkerNet).sapperRun(c.sapperCheckers[i]));
        }
    }

    /// Unchecked, a mistyped address deploys a pot on an account without code, or a registry nobody can register on.
    function test_aTokenOrRegistryWithoutCodeIsNamed() public {
        Deploy.Config memory c = _base();
        c.settlementToken = makeAddr("not a token");
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.NotAContract.selector, "SETTLEMENT_TOKEN", c.settlementToken));
        script.deploy("params-test");

        c = _base();
        c.identity = makeAddr("not a registry");
        script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.NotAContract.selector, "IDENTITY_REGISTRY", c.identity));
        script.deploy("params-test");
    }

    /// A claim that cannot be rated before its rating window ends refunds, so the window has to outlast a
    /// replay round with both Checker windows at their longest.
    function test_aRatingWindowShorterThanACheckerRoundIsRefused() public {
        Deploy.Config memory c = _base();
        c.ratingWindow = 2 days - 1;
        ConfiguredDeploy script = new ConfiguredDeploy(c, p);
        vm.expectRevert(abi.encodeWithSelector(Deploy.BelowMinimum.selector, "RATING_WINDOW", 2 days - 1, 2 days));
        script.deploy("params-test");

        c.ratingWindow = 2 days;
        Deploy.Deployment memory d = new ConfiguredDeploy(c, p).deploy("params-test");
        SapperCheckerNet net = SapperCheckerNet(d.checkerNet);
        assertEq(SapperSettlementGate(d.gate).ratingWindow(), uint256(net.MAX_WINDOW()) * 2);
    }
}
