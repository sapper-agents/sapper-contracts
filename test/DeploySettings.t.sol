// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Settings} from "../script/Settings.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {ScriptEnv, PrefixedDeploy} from "./ScriptEnv.sol";
import {MockUSDG, MockIdentity} from "./mocks/Mocks.sol";

/// The deploy script's settings as a deployer writes them. Each test reads its own copy of the environment.
contract DeploySettingsTest is ScriptEnv {
    address constant ONE = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address constant TWO = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;

    MockUSDG usdg;
    address identity;

    function setUp() public {
        usdg = new MockUSDG();
        usdg.mint(address(this), 1_000_000e6);
        identity = address(new MockIdentity());
    }

    /// A script whose required settings are all set, under a prefix of the test's own.
    function _script(string memory test) internal returns (PrefixedDeploy script, string memory prefix) {
        return _scriptWithout(test, "");
    }

    function _scriptWithout(string memory test, string memory unset)
        internal
        returns (PrefixedDeploy script, string memory prefix)
    {
        prefix = _isolated(string.concat("deploy-settings/", test));
        string[5] memory required = ["SETTLEMENT_TOKEN", "TREASURY", "KEEPER", "GUARDIAN", "RESOLVER"];
        address[5] memory values =
            [address(usdg), makeAddr("treasury"), makeAddr("keeper"), makeAddr("guardian"), makeAddr("resolver")];
        for (uint256 i; i < required.length; ++i) {
            if (keccak256(bytes(required[i])) != keccak256(bytes(unset))) {
                _setEnv(prefix, required[i], vm.toString(values[i]));
            }
        }
        _setEnv(prefix, "IDENTITY_REGISTRY", vm.toString(identity));
        script = new PrefixedDeploy(prefix);
    }

    /// `vm.envOr` used to deploy with the default when it could not parse a value.
    function _refuses(PrefixedDeploy script, string memory named) internal {
        string memory message = _cheatcodeFailure(address(script), abi.encodeCall(Deploy.run, ()));
        assertTrue(vm.contains(message, string.concat("failed parsing ", named)), message);
    }

    function test_anOwnerOneDigitShortStopsTheDeploy() public {
        (PrefixedDeploy script, string memory p) = _script("owner");
        _setEnv(p, "OWNER", "0x70997970C51812dc3A010C7d01b50e0d17dc79C");
        _refuses(script, string.concat("$", p, "OWNER"));
    }

    function test_sapperCheckersOnAnotherSeparatorStopTheDeploy() public {
        (PrefixedDeploy script, string memory p) = _script("separator");
        _setEnv(p, "SAPPER_CHECKERS", string.concat(vm.toString(ONE), ";", vm.toString(TWO)));
        _refuses(script, string.concat("$", p, "SAPPER_CHECKERS"));
    }

    function test_aShortSapperCheckerStopsTheDeploy() public {
        (PrefixedDeploy script, string memory p) = _script("short-checker");
        _setEnv(p, "SAPPER_CHECKERS", string.concat(vm.toString(ONE), ",0x3C44CdDdB6a900fa2b585dd299e03d12FA42"));
        _refuses(script, '"0x3C44CdDdB6a900fa2b585dd299e03d12FA42"');
    }

    function test_openOperatorsOtherThanTrueOrFalseStopsTheDeploy() public {
        (PrefixedDeploy script, string memory p) = _script("open-operators");
        _setEnv(p, "OPEN_OPERATORS", "yes");
        _refuses(script, string.concat("$", p, "OPEN_OPERATORS"));
    }

    function test_aRatingWindowInDaysStopsTheDeploy() public {
        (PrefixedDeploy script, string memory p) = _script("rating-window");
        _setEnv(p, "RATING_WINDOW", "3d");
        _refuses(script, string.concat("$", p, "RATING_WINDOW"));
    }

    function test_aDeployWithoutAGuardianOrResolverStops() public {
        (PrefixedDeploy script,) = _scriptWithout("no-guardian", "GUARDIAN");
        vm.expectRevert(abi.encodeWithSelector(Settings.MissingSetting.selector, "GUARDIAN"));
        script.run();

        (script,) = _scriptWithout("no-resolver", "RESOLVER");
        vm.expectRevert(abi.encodeWithSelector(Settings.MissingSetting.selector, "RESOLVER"));
        script.run();
    }

    /// Either one used to fall back to the deploying account.
    function test_aZeroGuardianOrResolverStopsTheDeploy() public {
        (PrefixedDeploy script, string memory p) = _script("zero-guardian");
        _setEnv(p, "GUARDIAN", vm.toString(address(0)));
        vm.expectRevert(abi.encodeWithSelector(Deploy.ZeroSetting.selector, "GUARDIAN"));
        script.run();

        (script, p) = _script("zero-resolver");
        _setEnv(p, "RESOLVER", vm.toString(address(0)));
        vm.expectRevert(abi.encodeWithSelector(Deploy.ZeroSetting.selector, "RESOLVER"));
        script.run();
    }

    /// Zero used to mean "keep the gate's default"; the gate's setter refuses it.
    function test_aZeroWindowIsRefusedRatherThanReadAsUnset() public {
        (PrefixedDeploy script, string memory p) = _script("zero-resolver-window");
        _setEnv(p, "RESOLVER_WINDOW", "0");
        vm.expectRevert(abi.encodeWithSelector(Deploy.BelowMinimum.selector, "RESOLVER_WINDOW", 0, 1));
        script.run();
    }

    function test_aZeroRatingWindowIsRefused() public {
        (PrefixedDeploy script, string memory p) = _script("zero-rating-window");
        _setEnv(p, "RATING_WINDOW", "0");
        vm.expectRevert(abi.encodeWithSelector(Deploy.BelowMinimum.selector, "RATING_WINDOW", 0, 2 days));
        script.run();
    }
}
