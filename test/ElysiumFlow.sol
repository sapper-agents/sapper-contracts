// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {Settings} from "../script/Settings.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {DeployElysium} from "../script/DeployElysium.s.sol";
import {SapperScope} from "../src/SapperScope.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperValidationRegistry} from "../src/SapperValidationRegistry.sol";
import {SapperReceiptLog} from "../src/SapperReceiptLog.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {MockSapr, OwnedTarget} from "./mocks/Mocks.sol";
import {ScriptEnv, Prefixed} from "./ScriptEnv.sol";

/// The Elysium script with its optional settings handed in.
contract ElysiumScript is DeployElysium, Prefixed {
    address[] private _checkers;

    constructor(address[] memory checkers, string memory prefix) Prefixed(prefix) {
        _checkers = checkers;
    }

    function _var(string memory setting) internal view override(Settings, Prefixed) returns (string memory) {
        return super._var(setting);
    }

    function _operatorConfig(Config memory c) internal view override {
        c.ratingWindow = 0;
        c.resolverWindow = 0;
        c.operatorSlashBps = 1_000;
        c.operatorMaxOpenClaims = 4;
        c.sapperCheckers = _checkers;
    }
}

/// The Elysium deploy script's suite run end to end: opt-in, both funding paths in USDC, three Sapper-run
/// Checkers staked in $SAPR, claim, draw in a later block, replay, rating, settlement split, receipt anchor
/// and the validation record.
abstract contract ElysiumFlow is ScriptEnv {
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant SAPR = address(uint160(uint256(keccak256("sapper.test.sapr"))));
    uint256 constant CLIENT_KEY = 0xC11E;
    uint256 constant POT = 25_000e6;
    uint256 constant CRIT = 10_000e6;

    address keeper = makeAddr("keeper");
    address[3] safeOwners = [makeAddr("safe owner 1"), makeAddr("safe owner 2"), makeAddr("safe owner 3")];
    address treasury;
    address breaker = makeAddr("breakerOperator");
    address disclosure = makeAddr("disclosure");

    Deploy.Deployment d;
    string prefix;

    /// Deploys the suite, writing its file to out/test-deployments/<dir>. $SAPR is placed once, so a second
    /// deploy in the same test sees the same supply.
    function _deployElysium(string memory dir, string memory name) internal {
        if (SAPR.code.length == 0) deployCodeTo("Mocks.sol:MockSapr", SAPR);
        prefix = _isolated(dir);
        _setEnv(prefix, "SAPR_TOKEN", vm.toString(SAPR));
        _setEnv(
            prefix,
            "TREASURY_SAFE_OWNERS",
            string.concat(vm.toString(safeOwners[0]), ",", vm.toString(safeOwners[1]), ",", vm.toString(safeOwners[2]))
        );
        _setEnv(prefix, "KEEPER", vm.toString(keeper));
        d = new ElysiumScript(_checkers(), prefix).deploy(name);
        treasury = SapperBountyPot(d.pot).treasury();
    }

    function _checkers() internal returns (address[] memory checkers) {
        checkers = new address[](3);
        for (uint256 i; i < 3; ++i) {
            checkers[i] = makeAddr(string.concat("checker", vm.toString(i)));
        }
    }

    function _usdc(address to, uint256 amount) internal virtual;

    bytes32 constant FINDING = keccak256("elysium-finding");
    bytes32 constant RESULT = keccak256("replay result");

    function _runFlow() internal {
        address client = vm.addr(CLIENT_KEY);
        address vault = address(new OwnedTarget(client));
        vm.prank(client);
        SapperScope(d.scope).optIn(vault, uint64(block.chainid), keccak256("rules"), disclosure, "");
        _fundBothWays(client);
        uint256 agentId = _registerBreaker();
        _stakeCheckers();

        SapperSettlementGate gate = SapperSettlementGate(d.gate);
        uint256 bond = _postBond();
        vm.prank(keeper);
        gate.claim(
            FINDING, vault, uint64(block.chainid), uint64(block.number), keccak256("bundle"), breaker, agentId, 0
        );
        assertEq(SapperBountyPot(d.pot).lockedBalance(client), CRIT);
        vm.roll(block.number + 1);
        SapperCheckerNet(d.checkerNet).draw(FINDING);
        address[] memory assigned = _replay();

        address[] memory workers = new address[](1);
        workers[0] = breaker;
        uint16[] memory bps = new uint16[](1);
        bps[0] = 10_000;
        vm.prank(keeper);
        gate.rate(FINDING, Severity.Critical, keccak256("root cause"), workers, bps);
        vm.warp(block.timestamp + gate.reviewWindow());
        SapperBountyPot(d.pot).settle(FINDING);
        assertEq(uint8(gate.status(FINDING)), uint8(SapperSettlementGate.Status.Settled));

        _checkSplit(client, assigned);
        _checkReceiptAndValidation(agentId);

        assertEq(gate.bondCredit(breaker), bond);
        vm.prank(breaker);
        gate.withdrawBondCredit(bond);
        assertEq(IERC20(SAPR).balanceOf(breaker), bond);
    }

    /// @dev The Breaker bonds the Critical tier, 0.05% of $SAPR's supply, from its own key.
    function _postBond() private returns (uint256 bond) {
        SapperSettlementGate gate = SapperSettlementGate(d.gate);
        bond = gate.bondFor(Severity.Critical);
        assertEq(bond, IERC20(SAPR).totalSupply() * 5 / 10_000);
        IERC20(SAPR).transfer(breaker, bond);
        vm.startPrank(breaker);
        IERC20(SAPR).approve(d.gate, bond);
        gate.postBond(FINDING, Severity.Critical);
        vm.stopPrank();
        assertEq(IERC20(SAPR).balanceOf(d.gate), bond);
    }

    function _fundBothWays(address client) private {
        SapperBountyPot pot = SapperBountyPot(d.pot);
        _usdc(client, POT);
        vm.startPrank(client);
        IERC20(USDC).approve(d.pot, 15_000e6);
        pot.fund(15_000e6);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(client, d.pot, 10_000e6, deadline);
        pot.fundWithPermit(10_000e6, deadline, v, r, s);
        vm.stopPrank();
        assertEq(pot.unlockedBalance(client), POT);
    }

    function _registerBreaker() private returns (uint256 agentId) {
        IdentityRegistryUpgradeable identity = IdentityRegistryUpgradeable(d.identity);
        vm.startPrank(breaker);
        agentId = identity.register("https://api.sapperagents.com/agents/breaker.json");
        identity.setApprovalForAll(d.gate, true);
        vm.stopPrank();
        assertGt(agentId, 0);
    }

    function _stakeCheckers() private {
        SapperCheckerNet net = SapperCheckerNet(d.checkerNet);
        uint256 minStake = net.minStake();
        assertEq(minStake, IERC20(SAPR).totalSupply() / 1_000);
        address[] memory checkers = _checkers();
        for (uint256 i; i < checkers.length; ++i) {
            address c = checkers[i];
            assertTrue(net.sapperRun(c));
            IERC20(SAPR).transfer(c, minStake);
            vm.startPrank(c);
            IERC20(SAPR).approve(d.checkerNet, minStake);
            net.stake(minStake);
            vm.stopPrank();
        }
    }

    function _replay() private returns (address[] memory assigned) {
        SapperCheckerNet net = SapperCheckerNet(d.checkerNet);
        assigned = net.round(FINDING).assigned;
        for (uint256 i; i < assigned.length; ++i) {
            bytes32 commitment = net.commitmentOf(FINDING, assigned[i], true, RESULT, _salt(assigned[i]));
            vm.prank(assigned[i]);
            net.commit(FINDING, commitment);
        }
        for (uint256 i; i < assigned.length; ++i) {
            vm.prank(assigned[i]);
            net.reveal(FINDING, true, RESULT, _salt(assigned[i]));
        }
        net.finalize(FINDING);
    }

    function _salt(address checker) private pure returns (bytes32) {
        return keccak256(abi.encode(FINDING, checker));
    }

    function _checkSplit(address client, address[] memory assigned) private {
        SapperBountyPot pot = SapperBountyPot(d.pot);
        assertEq(pot.earningsOf(breaker), 8_000e6);
        assertEq(pot.earningsOf(d.burnBuffer), 500e6);
        uint256 each = 500e6 / assigned.length;
        for (uint256 i; i < assigned.length; ++i) {
            assertEq(pot.earningsOf(assigned[i]), each);
        }
        assertEq(pot.earningsOf(treasury), 1_000e6 + 500e6 - assigned.length * each);
        assertEq(pot.unlockedBalance(client), POT - CRIT);
        assertEq(IERC20(USDC).balanceOf(d.pot), POT);

        vm.prank(breaker);
        pot.withdrawEarnings(8_000e6);
        assertEq(IERC20(USDC).balanceOf(breaker), 8_000e6);
    }

    function _checkReceiptAndValidation(uint256 agentId) private {
        bytes32 root = keccak256("receipt root");
        vm.prank(keeper);
        SapperReceiptLog(d.receiptLog).anchor(FINDING, root, 8);
        assertEq(SapperReceiptLog(d.receiptLog).anchorOf(FINDING).root, root);

        SapperValidationRegistry validation = SapperValidationRegistry(d.validation);
        (address validator, uint256 recordAgent, uint8 response, bytes32 responseHash, string memory tag,) =
            validation.getValidationStatus(SapperSettlementGate(d.gate).validationRequestOf(FINDING));
        assertEq(validator, d.gate);
        assertEq(recordAgent, agentId);
        assertEq(response, 100);
        assertEq(responseHash, RESULT);
        assertEq(tag, "critical");
        (uint64 count, uint8 average) = validation.getSummary(agentId, new address[](0), "");
        assertEq(count, 1);
        assertEq(average, 100);
    }

    function _permit(address owner, address spender, uint256 value, uint256 deadline)
        internal
        view
        returns (uint8, bytes32, bytes32)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner,
                spender,
                value,
                IERC20Permit(USDC).nonces(owner),
                deadline
            )
        );
        return
            vm.sign(
                CLIENT_KEY, keccak256(abi.encodePacked("\x19\x01", IERC20Permit(USDC).DOMAIN_SEPARATOR(), structHash))
            );
    }
}
