// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SapperFixBond} from "../src/SapperFixBond.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {Settings} from "./Settings.sol";

/// @notice Deploys the fix bond next to an existing Sapper deployment and writes
/// deployments/<name>.fix-bond.json, constructor arguments included for verification.
/// Required env: SAPR_TOKEN (18 decimals). GATE, VERIFIER and TREASURY default to the settlement gate, keeper and
/// treasury in deployments/<name>.json. Optional env: OWNER (receives a two-step ownership offer;
/// the broadcasting account owns the bond until it accepts), DEPLOYMENT_NAME (the suite's file name,
/// default the chain id), DEPLOYMENTS_DIR (in place of deployments/).
///
/// Elysium (chain 99901):
///   SAPR_TOKEN=0x... forge script script/DeployFixBond.s.sol --rpc-url https://rpc.elysium.kinetiq.xyz \
///     --private-key $ADMIN_KEY --broadcast --slow
///   forge verify-contract <bond> src/SapperFixBond.sol:SapperFixBond --chain 99901 --verifier blockscout \
///     --verifier-url https://elysium.kinetiq.xyz/api/verify --constructor-args <constructorArgs from the json>
///   forge verify-contract <bond> src/SapperFixBond.sol:SapperFixBond --chain 99901 --verifier sourcify \
///     --constructor-args <constructorArgs from the json>
contract DeployFixBond is Settings {
    struct Config {
        address token;
        address gate;
        address verifier;
        address treasury;
        address owner;
    }

    /// @notice $SAPR's decimals. Any other count means another token, most likely the six-decimal stablecoin.
    uint8 public constant SAPR_DECIMALS = 18;

    error BadToken(address token);
    error WrongDecimals(address token, uint8 decimals, uint8 expected);
    error BadGate(address gate);

    function run() external returns (SapperFixBond) {
        return deploy(_config());
    }

    function deploy(Config memory c) public returns (SapperFixBond bond) {
        if (c.token.code.length == 0) revert BadToken(c.token);
        uint8 decimals = IERC20Metadata(c.token).decimals();
        if (decimals != SAPR_DECIMALS) revert WrongDecimals(c.token, decimals, SAPR_DECIMALS);
        // The bond reads findings through the gate, so the address must answer as one.
        if (c.gate.code.length == 0 || SapperSettlementGate(c.gate).keeper() == address(0)) revert BadGate(c.gate);
        uint256 startBlock = block.number;

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        bond = new SapperFixBond(c.token, c.gate, c.verifier, c.treasury, deployer);
        if (c.owner != address(0) && c.owner != deployer) bond.transferOwnership(c.owner);
        vm.stopBroadcast();

        _write(c, bond, deployer, startBlock);
    }

    function _config() private view returns (Config memory c) {
        string memory path = _deploymentFile(".json");
        string memory home = vm.exists(path) ? vm.readFile(path) : "";
        c.token = _envAddress("SAPR_TOKEN");
        c.gate = _setting("GATE", home, ".SapperSettlementGate");
        c.verifier = _setting("VERIFIER", home, ".keeper");
        c.treasury = _setting("TREASURY", home, ".treasury");
        c.owner = _envOr("OWNER", address(0));
    }

    function _setting(string memory name, string memory home, string memory key) private view returns (address) {
        address fromEnv = _envOr(name, address(0));
        if (fromEnv != address(0) || bytes(home).length == 0) return fromEnv;
        return vm.parseJsonAddress(home, key);
    }

    function _write(Config memory c, SapperFixBond bond, address deployer, uint256 startBlock) private {
        string memory k = "fixBond";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", startBlock);
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "pendingOwner", c.owner == deployer ? address(0) : c.owner);
        vm.serializeAddress(k, "saprToken", c.token);
        vm.serializeAddress(k, "gate", c.gate);
        vm.serializeAddress(k, "verifier", c.verifier);
        vm.serializeAddress(k, "treasury", c.treasury);
        vm.serializeBytes(k, "constructorArgs", abi.encode(c.token, c.gate, c.verifier, c.treasury, deployer));
        string memory json = vm.serializeAddress(k, "SapperFixBond", address(bond));
        vm.createDir(_deployments(), true);
        vm.writeJson(json, _deploymentFile(".fix-bond.json"));
    }
}
