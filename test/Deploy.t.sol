// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Deploy} from "../script/Deploy.s.sol";
import {SapperScope} from "../src/SapperScope.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperValidationRegistry} from "../src/SapperValidationRegistry.sol";
import {SapperReceiptLog} from "../src/SapperReceiptLog.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {MockUSDG, MockIdentity} from "./mocks/Mocks.sol";
import {ScriptEnv, PrefixedDeploy} from "./ScriptEnv.sol";

contract DeployTest is ScriptEnv {
    string constant DIR = "deploy";
    string p;
    address usdg;
    address identity;
    address treasury = makeAddr("treasury");
    address keeper = makeAddr("keeper");
    address guardian = makeAddr("guardian");
    address resolver = makeAddr("resolver");
    address safe = makeAddr("safe");

    function setUp() public {
        usdg = address(new MockUSDG());
        MockUSDG(usdg).mint(address(this), 1_000_000e6);
        identity = address(new MockIdentity());
        p = _isolated(DIR);
        _setEnv(p, "SETTLEMENT_TOKEN", vm.toString(usdg));
        _setEnv(p, "TREASURY", vm.toString(treasury));
        _setEnv(p, "KEEPER", vm.toString(keeper));
        _setEnv(p, "GUARDIAN", vm.toString(guardian));
        _setEnv(p, "RESOLVER", vm.toString(resolver));
        _setEnv(p, "IDENTITY_REGISTRY", vm.toString(identity));
        _setEnv(p, "OWNER", vm.toString(safe));
    }

    function test_deploysAndWiresEverything() public {
        Deploy.Deployment memory d = new PrefixedDeploy(p).run();

        SapperSettlementGate gate = SapperSettlementGate(d.gate);
        assertEq(address(gate.scope()), d.scope);
        assertEq(address(gate.pot()), d.pot);
        assertEq(address(gate.checkerNet()), d.checkerNet);
        assertEq(address(gate.validation()), d.validation);
        assertEq(gate.keeper(), keeper);
        assertEq(gate.guardian(), guardian);
        assertEq(gate.disputeResolver(), resolver);
        assertEq(gate.ratingWindow(), 7 days);

        SapperBountyPot pot = SapperBountyPot(d.pot);
        assertEq(address(pot.gate()), d.gate);
        assertEq(address(pot.token()), usdg);
        assertEq(pot.treasury(), treasury);
        assertEq(pot.burnBuffer(), d.burnBuffer);

        SapperCheckerNet net = SapperCheckerNet(d.checkerNet);
        assertEq(address(net.gate()), d.gate);
        assertEq(address(net.stakeToken()), usdg);
        assertEq(net.minStake(), 100e6);

        assertEq(SapperValidationRegistry(d.validation).getIdentityRegistry(), identity);
        assertEq(SapperReceiptLog(d.receiptLog).keeper(), keeper);
        assertEq(SapperScope(d.scope).controlAttester(), address(0));

        SapperOperators operators = SapperOperators(d.operators);
        assertEq(address(operators.gate()), d.gate);
        assertEq(address(operators.checkerNet()), d.checkerNet);
        assertEq(address(operators.stakeToken()), usdg);
        assertEq(address(operators.identity()), identity);
        assertEq(operators.pendingOwner(), safe);
        assertEq(gate.operators(), address(0));
        assertEq(address(operators.scope()), d.scope);
        assertEq(vm.parseJsonAddressArray(json0(), ".sapperCheckers").length, 0);

        assertEq(gate.owner(), d.deployer);
        assertEq(gate.pendingOwner(), safe);
        assertEq(pot.pendingOwner(), safe);
        assertEq(net.pendingOwner(), safe);

        string memory json = _readDeployment(DIR, "31337.json");
        assertEq(vm.parseJsonAddress(json, ".SapperSettlementGate"), d.gate);
        assertEq(vm.parseJsonAddress(json, ".SapperBountyPot"), d.pot);
        assertEq(vm.parseJsonUint(json, ".chainId"), 31337);
        assertEq(vm.parseJsonAddress(json, ".asset"), usdg);
        assertEq(vm.parseJsonAddress(json, ".identityRegistry"), identity);
        assertEq(vm.parseJsonAddress(json, ".pendingOwner"), safe);
        assertEq(vm.parseJsonUint(json, ".ratingWindow"), 7 days);
        assertEq(vm.parseJsonUint(json, ".settleGrace"), 14 days);
        assertEq(vm.parseJsonUint(json, ".resolverWindow"), 3 days);
        assertEq(vm.parseJsonAddress(json, ".bondToken"), usdg);
        assertEq(vm.parseJsonUint(json, ".bondCritical"), 500e6);
        assertEq(address(gate.bondToken()), usdg);
        assertEq(vm.parseJsonAddress(json, ".SapperOperators"), d.operators);
        assertEq(vm.parseJsonBool(json, ".operatorsOpen"), false);
        assertEq(vm.parseJsonUint(json, ".operatorSlashBps"), 1_000);
        assertEq(vm.parseJsonUint(json, ".operatorMaxOpenClaims"), 4);

        _setEnv(p, "RATING_WINDOW", vm.toString(uint256(2 days)));
        _setEnv(p, "RESOLVER_WINDOW", vm.toString(uint256(1 days)));
        MockUSDG sapr = new MockUSDG();
        sapr.mint(address(this), 1_000_000_000e6);
        _setEnv(p, "STAKE_TOKEN", vm.toString(address(sapr)));
        // 100e6 is a minimum only for the six-decimal stablecoin, so another stake token names its own.
        Deploy unpriced = new PrefixedDeploy(p);
        vm.expectRevert(Deploy.MinStakeRequired.selector);
        unpriced.run();
        _setEnv(p, "MIN_STAKE", vm.toString(uint256(1_000_000e6)));
        _setEnv(p, "OPEN_OPERATORS", "true");
        _setEnv(p, "OPERATOR_SLASH_BPS", "2000");
        _setEnv(p, "OPERATOR_MAX_OPEN_CLAIMS", "2");
        address[2] memory ours = [makeAddr("checker one"), makeAddr("checker two")];
        _setEnv(p, "SAPPER_CHECKERS", string.concat(vm.toString(ours[0]), ",", vm.toString(ours[1])));
        Deploy.Deployment memory e = new PrefixedDeploy(p).run();
        assertEq(SapperSettlementGate(e.gate).operators(), e.operators);
        assertEq(address(SapperOperators(e.operators).stakeToken()), address(sapr));
        assertEq(SapperCheckerNet(e.checkerNet).minStake(), 1_000_000e6);
        assertEq(SapperOperators(e.operators).slashBps(), 2_000);
        assertEq(SapperOperators(e.operators).maxOpenClaims(), 2);
        assertTrue(SapperCheckerNet(e.checkerNet).sapperRun(ours[0]));
        assertTrue(SapperCheckerNet(e.checkerNet).sapperRun(ours[1]));
        assertFalse(SapperCheckerNet(e.checkerNet).sapperRun(keeper));
        assertEq(SapperSettlementGate(e.gate).ratingWindow(), 2 days);
        assertEq(SapperSettlementGate(e.gate).resolverWindow(), 1 days);
        json = _readDeployment(DIR, "31337.json");
        assertEq(vm.parseJsonUint(json, ".ratingWindow"), 2 days);
        assertEq(vm.parseJsonUint(json, ".resolverWindow"), 1 days);
        assertEq(vm.parseJsonUint(json, ".bondCritical"), 500_000e6);
        assertEq(vm.parseJsonUint(json, ".bondHigh"), 200_000e6);
        assertEq(vm.parseJsonUint(json, ".bondMedium"), 50_000e6);
        assertEq(vm.parseJsonBool(json, ".operatorsOpen"), true);
        assertEq(vm.parseJsonUint(json, ".operatorSlashBps"), 2_000);
        assertEq(vm.parseJsonAddressArray(json, ".sapperCheckers").length, 2);

        // Read from the environment, an oversized setting stops the deploy rather than being truncated.
        Deploy script = new PrefixedDeploy(p);
        _setEnv(p, "OPERATOR_SLASH_BPS", "70000");
        vm.expectRevert(abi.encodeWithSelector(Deploy.OutOfRange.selector, "OPERATOR_SLASH_BPS", 70_000, 65_535));
        script.run();
        _setEnv(p, "OPERATOR_SLASH_BPS", "2000");
        _setEnv(p, "RATING_WINDOW", "18446744073709551617");
        vm.expectRevert(
            abi.encodeWithSelector(Deploy.OutOfRange.selector, "RATING_WINDOW", 2 ** 64 + 1, type(uint64).max)
        );
        script.run();
        _setEnv(p, "RATING_WINDOW", vm.toString(uint256(2 days)));
    }

    function json0() private view returns (string memory) {
        return _readDeployment(DIR, "31337.json");
    }
}
