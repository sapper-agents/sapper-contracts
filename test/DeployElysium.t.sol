// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {DeployElysium} from "../script/DeployElysium.s.sol";
import {SapperScope} from "../src/SapperScope.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperValidationRegistry} from "../src/SapperValidationRegistry.sol";
import {SapperReceiptLog} from "../src/SapperReceiptLog.sol";
import {SapperBurnBuffer} from "../src/SapperBurnBuffer.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {ElysiumFlow, ElysiumScript} from "./ElysiumFlow.sol";
import {MockUSDG} from "./mocks/Mocks.sol";
import {ISafe} from "../script/SafeTreasury.sol";
import {PrefixedSafe} from "./ScriptEnv.sol";

/// The Elysium script on a local chain that claims to be 99901, with a permit token where USDC lives.
contract DeployElysiumTest is ElysiumFlow {
    address constant SAFE_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    string constant DIR = "deploy-elysium";
    string constant NAME = "99901-test";

    function setUp() public {
        vm.chainId(99901);
        deployCodeTo("Mocks.sol:MockUSDG", USDC);
        deployCodeTo("Mocks.sol:MockSafeFactory", SAFE_FACTORY);
        _deployElysium(DIR, NAME);
    }

    function _usdc(address to, uint256 amount) internal override {
        MockUSDG(USDC).mint(to, amount);
    }

    function test_deploysTheSuiteWithSaprStakeAndAFreshIdentityRegistry() public {
        // Every test's setUp writes the same file; this one reads a file only it writes.
        _deployElysium("deploy-elysium/record", NAME);
        SapperBountyPot pot = SapperBountyPot(d.pot);
        SapperCheckerNet net = SapperCheckerNet(d.checkerNet);
        SapperSettlementGate gate = SapperSettlementGate(d.gate);

        assertEq(address(pot.token()), USDC);
        assertGt(treasury.code.length, 0);
        assertEq(ISafe(treasury).getThreshold(), 2);
        assertEq(ISafe(treasury).getOwners().length, 3);
        assertEq(ISafe(treasury).getOwners()[2], safeOwners[2]);
        assertEq(pot.burnBuffer(), d.burnBuffer);
        assertEq(address(pot.gate()), d.gate);
        assertEq(address(net.stakeToken()), SAPR);
        assertEq(net.minStake(), 1_000_000e18);
        assertEq(net.treasury(), treasury);
        assertEq(address(net.gate()), d.gate);
        assertEq(gate.keeper(), keeper);
        assertEq(gate.guardian(), d.deployer);
        assertEq(gate.disputeResolver(), d.deployer);
        assertEq(address(gate.bondToken()), SAPR);
        assertEq(gate.bondFor(Severity.Critical), 500_000e18);
        assertEq(gate.bondFor(Severity.High), 200_000e18);
        assertEq(gate.bondFor(Severity.Medium), 50_000e18);
        assertEq(gate.bondFor(Severity.Low), 0);
        assertEq(gate.resolverWindow(), 3 days);
        assertEq(SapperReceiptLog(d.receiptLog).keeper(), keeper);
        assertEq(SapperScope(d.scope).controlAttester(), address(0));

        assertEq(address(SapperOperators(d.operators).gate()), d.gate);
        assertEq(address(SapperOperators(d.operators).stakeToken()), SAPR);
        assertEq(SapperOperators(d.operators).slashBps(), 1_000);
        assertEq(SapperOperators(d.operators).maxOpenClaims(), 4);
        assertEq(gate.operators(), address(0));

        address[7] memory owned = [d.scope, d.burnBuffer, d.pot, d.checkerNet, d.gate, d.receiptLog, d.operators];
        for (uint256 i; i < owned.length; ++i) {
            assertEq(SapperBurnBuffer(owned[i]).owner(), d.deployer);
            assertEq(SapperBurnBuffer(owned[i]).pendingOwner(), address(0));
        }

        IdentityRegistryUpgradeable identity = IdentityRegistryUpgradeable(d.identity);
        assertEq(SapperValidationRegistry(d.validation).getIdentityRegistry(), d.identity);
        assertEq(identity.owner(), d.deployer);
        assertEq(identity.getVersion(), "2.0.0");
        assertEq(identity.name(), "AgentIdentity");
        assertEq(identity.ownerOf(0), d.deployer);
        assertEq(
            address(uint160(uint256(vm.load(d.identity, ERC1967Utils.IMPLEMENTATION_SLOT)))), d.identityImplementation
        );

        string memory json = _readDeployment("deploy-elysium/record", string.concat(NAME, ".json"));
        assertEq(vm.parseJsonUint(json, ".chainId"), 99901);
        assertEq(vm.parseJsonAddress(json, ".asset"), USDC);
        assertEq(vm.parseJsonAddress(json, ".stakeToken"), SAPR);
        assertEq(vm.parseJsonUint(json, ".minStake"), 1_000_000e18);
        assertEq(vm.parseJsonAddress(json, ".identityRegistry"), d.identity);
        assertEq(vm.parseJsonAddress(json, ".identityImplementation"), d.identityImplementation);
        assertEq(vm.parseJsonAddress(json, ".SapperSettlementGate"), d.gate);
        assertEq(vm.parseJsonAddress(json, ".pendingOwner"), address(0));
        assertEq(vm.parseJsonAddress(json, ".treasury"), treasury);
        assertEq(vm.parseJsonUint(json, ".bondCritical"), 500_000e18);
        assertEq(vm.parseJsonAddress(json, ".bondToken"), SAPR);
        assertEq(vm.parseJsonAddress(json, ".SapperOperators"), d.operators);
        assertEq(vm.parseJsonBool(json, ".operatorsOpen"), false);
        assertEq(vm.parseJsonAddressArray(json, ".sapperCheckers").length, 3);
    }

    function test_refusesFewerThanThreeSapperCheckers() public {
        address[] memory two = new address[](2);
        (two[0], two[1]) = (makeAddr("checker0"), makeAddr("checker1"));
        ElysiumScript script = new ElysiumScript(two, prefix);
        vm.expectRevert(abi.encodeWithSelector(DeployElysium.TooFewCheckers.selector, 2));
        script.deploy(NAME);
    }

    /// Three entries naming the same Checker, or the zero address, would pass the count of three.
    function test_refusesARepeatedOrZeroSapperChecker() public {
        address[] memory three = _checkers();
        three[2] = three[0];
        ElysiumScript script = new ElysiumScript(three, prefix);
        vm.expectRevert(abi.encodeWithSelector(Deploy.DuplicateSapperChecker.selector, three[0]));
        script.deploy(NAME);

        three = _checkers();
        three[1] = address(0);
        script = new ElysiumScript(three, prefix);
        vm.expectRevert(Deploy.ZeroSapperChecker.selector);
        script.deploy(NAME);
    }

    function test_reusesTheTreasurySafeWhenItAlreadyExists() public {
        address before = treasury;
        assertEq(new PrefixedSafe(prefix).predict(), before);
        _deployElysium(DIR, "99901-again-test");
        assertEq(treasury, before);
    }

    function test_runsAFindingFromOptInToTheValidationRecord() public {
        _runFlow();
    }

    function test_refusesAnyOtherChain() public {
        vm.chainId(4663);
        DeployElysium script = new DeployElysium();
        vm.expectRevert(abi.encodeWithSelector(DeployElysium.NotElysium.selector, 4663));
        script.deploy(NAME);
    }
}
