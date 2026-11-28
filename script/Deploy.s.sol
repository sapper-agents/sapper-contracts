// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IdentityRegistryUpgradeable} from "../vendor/erc-8004/IdentityRegistryUpgradeable.sol";
import {HardhatMinimalUUPS} from "../vendor/erc-8004/HardhatMinimalUUPS.sol";
import {SapperScope} from "../src/SapperScope.sol";
import {SapperBurnBuffer} from "../src/SapperBurnBuffer.sol";
import {SapperBountyPot} from "../src/SapperBountyPot.sol";
import {SapperCheckerNet} from "../src/SapperCheckerNet.sol";
import {SapperValidationRegistry} from "../src/SapperValidationRegistry.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperReceiptLog} from "../src/SapperReceiptLog.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {Severity} from "../src/interfaces/ISapperBountyPot.sol";
import {Settings} from "./Settings.sol";

/// @notice Deploys the full set and writes <DEPLOYMENTS_DIR>/<DEPLOYMENT_NAME or chain id>.json.
/// Required env: SETTLEMENT_TOKEN, TREASURY, KEEPER, GUARDIAN, RESOLVER.
/// Optional env: IDENTITY_REGISTRY (an existing ERC-8004 identity registry; unset deploys the standard's
/// reference registry behind its UUPS proxy), CONTROL_ATTESTER (0 disables remote opt-in), STAKE_TOKEN
/// (defaults to SETTLEMENT_TOKEN), MIN_STAKE (atomic units; required when STAKE_TOKEN is another token,
/// otherwise default 100e6), RATING_WINDOW (seconds, default 7 days, 2 to 30 days), RESOLVER_WINDOW
/// (seconds, default 3 days, at most 14 days), OWNER (receives a two-step ownership offer), DEPLOYMENT_NAME,
/// DEPLOYMENTS_DIR (under the project root, default deployments), OPEN_OPERATORS (true lets registered
/// operators claim from the start; otherwise the owner opens them later with gate.setOperators),
/// OPERATOR_SLASH_BPS (default 1000, at most 5000), OPERATOR_MAX_OPEN_CLAIMS (default 4), SAPPER_CHECKERS
/// (comma-separated checker addresses to flag as Sapper-run; a contract its client has not opened draws only
/// these, so a deployment without them cannot open a round on a closed contract). The checker net is deployed
/// before the gate, whose constructor sets the claim bonds from the stake token's supply: deploy once that
/// supply exists.
contract Deploy is Settings {
    struct Deployment {
        address deployer;
        address scope;
        address burnBuffer;
        address pot;
        address checkerNet;
        address identity;
        address identityImplementation;
        address validation;
        address gate;
        address receiptLog;
        address operators;
    }

    struct Config {
        address settlementToken;
        address treasury;
        address keeper;
        address guardian;
        address resolver;
        address identity;
        address attester;
        address stakeToken;
        uint256 minStake;
        uint256 ratingWindow;
        uint256 resolverWindow;
        address owner;
        bool openOperators;
        uint256 operatorSlashBps;
        uint256 operatorMaxOpenClaims;
        address[] sapperCheckers;
    }

    /// @notice The bounds the contracts' setters apply, mirrored because a contract's constants cannot be read
    /// before it exists. DeployConfigTest holds each to the deployed contract.
    uint256 public constant MAX_RATING_WINDOW = 30 days; // SapperSettlementGate.MAX_RATING_WINDOW
    uint256 public constant MAX_RESOLVER_WINDOW = 14 days; // SapperSettlementGate.MAX_RESOLVER_WINDOW
    uint256 public constant MAX_SLASH_BPS = 5_000; // SapperOperators.MAX_SLASH_BPS
    uint256 public constant MAX_CHECKER_WINDOW = 1 days; // SapperCheckerNet.MAX_WINDOW
    /// @notice The gate's own windows, which an unset setting keeps.
    uint256 public constant DEFAULT_RATING_WINDOW = 7 days; // SapperSettlementGate.ratingWindow
    uint256 public constant DEFAULT_RESOLVER_WINDOW = 3 days; // SapperSettlementGate.resolverWindow

    error ZeroSetting(string setting);
    error OutOfRange(string setting, uint256 value, uint256 max);
    error BelowMinimum(string setting, uint256 value, uint256 min);
    error NotAContract(string setting, address account);
    error MinStakeRequired();
    error EmptyStakeToken(address token);
    error ZeroSapperChecker();
    error DuplicateSapperChecker(address checker);

    function run() external returns (Deployment memory) {
        return deploy(_envOr("DEPLOYMENT_NAME", string("")));
    }

    /// @param name Output file name under DEPLOYMENTS_DIR; empty means the chain id.
    function deploy(string memory name) public returns (Deployment memory d) {
        d.deployer = _broadcaster();
        Config memory c = _config(d.deployer);
        _check(c);
        // On Arbitrum Orbit chains the script sees the chain's own block number, which is what Scout
        // indexes by, while block.number inside contracts is the parent chain's. Taken before the first
        // transaction, it is a safe start block.
        uint256 startBlock = block.number;

        vm.startBroadcast();
        c = _prepare(c);
        if (c.owner == address(0)) c.owner = d.deployer;
        if (c.identity == address(0)) (c.identity, d.identityImplementation) = _deployIdentity(c.owner);
        d.identity = c.identity;
        d.scope = address(new SapperScope(d.deployer, c.attester));
        d.burnBuffer = address(new SapperBurnBuffer(d.deployer));
        d.pot = address(new SapperBountyPot(c.settlementToken, c.treasury, d.burnBuffer, d.deployer));
        d.checkerNet = address(new SapperCheckerNet(c.stakeToken, c.treasury, c.minStake, d.deployer));
        d.validation = address(new SapperValidationRegistry(c.identity));
        d.gate = address(
            new SapperSettlementGate(
                d.scope, d.pot, d.checkerNet, d.validation, c.keeper, c.guardian, c.resolver, d.deployer
            )
        );
        d.receiptLog = address(new SapperReceiptLog(d.deployer, c.keeper));
        d.operators = address(new SapperOperators(d.gate, d.deployer));
        SapperBountyPot(d.pot).setGate(d.gate);
        SapperCheckerNet(d.checkerNet).setGate(d.gate);
        SapperSettlementGate gate = SapperSettlementGate(d.gate);
        if (c.ratingWindow != gate.ratingWindow()) gate.setRatingWindow(uint64(c.ratingWindow));
        if (c.resolverWindow != gate.resolverWindow()) gate.setResolverWindow(uint64(c.resolverWindow));
        if (c.operatorSlashBps != 1_000) SapperOperators(d.operators).setSlashBps(uint16(c.operatorSlashBps));
        if (c.operatorMaxOpenClaims != 4) {
            SapperOperators(d.operators).setMaxOpenClaims(uint32(c.operatorMaxOpenClaims));
        }
        if (c.openOperators) gate.setOperators(d.operators);
        for (uint256 i; i < c.sapperCheckers.length; ++i) {
            SapperCheckerNet(d.checkerNet).setSapperRun(c.sapperCheckers[i], true);
        }

        if (c.owner != d.deployer) {
            address[7] memory owned = [d.scope, d.burnBuffer, d.pot, d.checkerNet, d.gate, d.receiptLog, d.operators];
            for (uint256 i; i < owned.length; ++i) {
                Ownable2Step(owned[i]).transferOwnership(c.owner);
            }
        }
        vm.stopBroadcast();

        _write(c, d, startBlock, bytes(name).length == 0 ? vm.toString(block.chainid) : name);
    }

    /// @dev The account that will send the deploy, read from a broadcast that sends nothing.
    function _broadcaster() private returns (address account) {
        vm.startBroadcast();
        (, account,) = vm.readCallers();
        vm.stopBroadcast();
    }

    /// @dev The argument is the account that will send the deploy, for scripts whose roles default to it.
    function _config(address) internal view virtual returns (Config memory c) {
        c.settlementToken = _envAddress("SETTLEMENT_TOKEN");
        c.treasury = _envAddress("TREASURY");
        c.keeper = _envAddress("KEEPER");
        c.guardian = _envAddress("GUARDIAN");
        c.resolver = _envAddress("RESOLVER");
        c.identity = _envOr("IDENTITY_REGISTRY", address(0));
        c.attester = _envOr("CONTROL_ATTESTER", address(0));
        c.stakeToken = _envOr("STAKE_TOKEN", c.settlementToken);
        // 100e6 is 100 units of a six-decimal stablecoin; any other stake token names its own minimum.
        c.minStake = _envOr("MIN_STAKE", c.stakeToken == c.settlementToken ? uint256(100e6) : 0);
        c.ratingWindow = _envOr("RATING_WINDOW", DEFAULT_RATING_WINDOW);
        c.resolverWindow = _envOr("RESOLVER_WINDOW", DEFAULT_RESOLVER_WINDOW);
        c.owner = _envOr("OWNER", address(0));
        _operatorConfig(c);
    }

    function _operatorConfig(Config memory c) internal view virtual {
        c.openOperators = _envOr("OPEN_OPERATORS", false);
        c.operatorSlashBps = _envOr("OPERATOR_SLASH_BPS", uint256(1_000));
        c.operatorMaxOpenClaims = _envOr("OPERATOR_MAX_OPEN_CLAIMS", uint256(4));
        c.sapperCheckers = _envOr("SAPPER_CHECKERS", new address[](0));
    }

    /// @dev Runs before anything is sent. Each numeric setting is held to the bounds its setter applies, so a
    /// value out of range names its setting, and the narrowing casts in `deploy` never truncate one.
    function _check(Config memory c) internal view {
        _hasCode("SETTLEMENT_TOKEN", c.settlementToken);
        if (c.identity != address(0)) _hasCode("IDENTITY_REGISTRY", c.identity);
        // The gate prices claim bonds from the stake token's supply, so a token without one bonds nothing.
        if (c.stakeToken.code.length == 0 || IERC20(c.stakeToken).totalSupply() == 0) {
            revert EmptyStakeToken(c.stakeToken);
        }
        if (c.minStake == 0) revert MinStakeRequired();
        _nonZero("TREASURY", c.treasury);
        _nonZero("KEEPER", c.keeper);
        _nonZero("GUARDIAN", c.guardian);
        _nonZero("RESOLVER", c.resolver);
        // Rating waits for the replay round's commit and reveal windows, which the Checker net's owner can raise
        // to MAX_CHECKER_WINDOW each, and an unrated claim refunds when its rating window ends.
        _inRange("RATING_WINDOW", c.ratingWindow, 2 * MAX_CHECKER_WINDOW, MAX_RATING_WINDOW);
        _inRange("RESOLVER_WINDOW", c.resolverWindow, 1, MAX_RESOLVER_WINDOW);
        _inRange("OPERATOR_SLASH_BPS", c.operatorSlashBps, 0, MAX_SLASH_BPS);
        _inRange("OPERATOR_MAX_OPEN_CLAIMS", c.operatorMaxOpenClaims, 1, type(uint32).max);
        // A closed contract draws only these, so each has to be a real and distinct Checker.
        address[] memory ours = c.sapperCheckers;
        for (uint256 i; i < ours.length; ++i) {
            if (ours[i] == address(0)) revert ZeroSapperChecker();
            for (uint256 j; j < i; ++j) {
                if (ours[j] == ours[i]) revert DuplicateSapperChecker(ours[i]);
            }
        }
    }

    function _hasCode(string memory setting, address account) private view {
        if (account.code.length == 0) revert NotAContract(setting, account);
    }

    function _nonZero(string memory setting, address value) private pure {
        if (value == address(0)) revert ZeroSetting(setting);
    }

    function _inRange(string memory setting, uint256 value, uint256 min, uint256 max) private pure {
        if (value < min) revert BelowMinimum(setting, value, min);
        if (value > max) revert OutOfRange(setting, value, max);
    }

    /// @dev Runs inside the broadcast, before the suite, for settings that need transactions of their own.
    function _prepare(Config memory c) internal virtual returns (Config memory) {
        return c;
    }

    /// @dev The reference registry is initialised in two steps (proxy -> minimal UUPS -> registry) so the
    /// registry's `initialize` runs under an owner, as in the standard's own deployments. A fresh registry
    /// numbers agents from 0, which the settlement gate reads as "no agent", so the deployer takes id 0.
    function _deployIdentity(address owner) private returns (address proxy, address implementation) {
        implementation = address(new IdentityRegistryUpgradeable());
        proxy = address(
            new ERC1967Proxy(
                address(new HardhatMinimalUUPS()), abi.encodeCall(HardhatMinimalUUPS.initialize, (address(0)))
            )
        );
        UUPSUpgradeable(proxy)
            .upgradeToAndCall(implementation, abi.encodeCall(IdentityRegistryUpgradeable.initialize, ()));
        IdentityRegistryUpgradeable(proxy).register();
        if (owner != OwnableUpgradeable(proxy).owner()) OwnableUpgradeable(proxy).transferOwnership(owner);
    }

    function _write(Config memory c, Deployment memory d, uint256 startBlock, string memory name) private {
        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", startBlock);
        vm.serializeAddress(k, "deployer", d.deployer);
        vm.serializeAddress(k, "pendingOwner", c.owner == d.deployer ? address(0) : c.owner);
        vm.serializeAddress(k, "asset", c.settlementToken);
        vm.serializeAddress(k, "stakeToken", c.stakeToken);
        vm.serializeUint(k, "minStake", c.minStake);
        vm.serializeAddress(k, "treasury", c.treasury);
        vm.serializeAddress(k, "keeper", c.keeper);
        vm.serializeAddress(k, "guardian", c.guardian);
        vm.serializeAddress(k, "disputeResolver", c.resolver);
        vm.serializeAddress(k, "controlAttester", c.attester);
        vm.serializeAddress(k, "identityRegistry", d.identity);
        if (d.identityImplementation != address(0)) {
            vm.serializeAddress(k, "identityImplementation", d.identityImplementation);
        }
        SapperSettlementGate gate = SapperSettlementGate(d.gate);
        vm.serializeUint(k, "ratingWindow", gate.ratingWindow());
        vm.serializeUint(k, "reviewWindow", gate.reviewWindow());
        vm.serializeUint(k, "settleGrace", gate.settleGrace());
        vm.serializeUint(k, "resolverWindow", gate.resolverWindow());
        _writeBonds(k, gate);
        _writeOperators(k, gate, SapperOperators(d.operators));
        vm.serializeAddress(k, "sapperCheckers", c.sapperCheckers);
        vm.serializeAddress(k, "SapperScope", d.scope);
        vm.serializeAddress(k, "SapperBurnBuffer", d.burnBuffer);
        vm.serializeAddress(k, "SapperBountyPot", d.pot);
        vm.serializeAddress(k, "SapperCheckerNet", d.checkerNet);
        vm.serializeAddress(k, "SapperValidationRegistry", d.validation);
        vm.serializeAddress(k, "SapperSettlementGate", d.gate);
        string memory json = vm.serializeAddress(k, "SapperReceiptLog", d.receiptLog);
        string memory dir = _deployments();
        vm.createDir(dir, true);
        vm.writeJson(json, string.concat(dir, "/", name, ".json"));
    }

    function _writeOperators(string memory k, SapperSettlementGate gate, SapperOperators operators) private {
        vm.serializeAddress(k, "SapperOperators", address(operators));
        vm.serializeBool(k, "operatorsOpen", gate.operators() == address(operators));
        vm.serializeUint(k, "operatorSlashBps", operators.slashBps());
        vm.serializeUint(k, "operatorMaxOpenClaims", operators.maxOpenClaims());
    }

    function _writeBonds(string memory k, SapperSettlementGate gate) private {
        vm.serializeAddress(k, "bondToken", address(gate.bondToken()));
        vm.serializeUint(k, "bondCritical", gate.bondFor(Severity.Critical));
        vm.serializeUint(k, "bondHigh", gate.bondFor(Severity.High));
        vm.serializeUint(k, "bondMedium", gate.bondFor(Severity.Medium));
        vm.serializeUint(k, "bondLow", gate.bondFor(Severity.Low));
    }
}
