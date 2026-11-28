// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SapperBoost} from "../src/SapperBoost.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {ISapperFindings, ISapperControl} from "../src/interfaces/ISapperFindings.sol";
import {Settings} from "./Settings.sol";

/// @notice Deploys SapperBoost beside an existing settlement gate and writes
/// deployments/<name>.boost.json. The contract has no owner, so there is nothing to hand over; the
/// gate's owner calls gate.setBoost(<SapperBoost>) afterwards so a claim checkpoints its boost itself.
/// Required env: SAPR_TOKEN (18 decimals). Optional env: DEPLOYMENT_NAME (default: the chain id), GATE (default:
/// SapperSettlementGate in deployments/<name>.json), BOOST_NOTICE (seconds, default 7 days),
/// BOOST_EXIT_WINDOW (default 3 days), BOOST_MAX_OPEN (default 120 days, the gate's longest
/// claim-to-settlement path, and never less), DEPLOYMENTS_DIR (in place of deployments/).
contract DeployBoost is Settings {
    /// @notice The gate's longest claim-to-settlement path at its limits: 30 days to rate, 30 to
    /// review and 60 of settlement grace. Used for a gate that does not report its own limits.
    uint256 public constant LONGEST_SETTLEMENT = 120 days;
    /// @notice $SAPR's decimals. Any other count means another token, most likely the six-decimal stablecoin.
    uint8 public constant SAPR_DECIMALS = 18;

    error BadToken(address token);
    error WrongDecimals(address token, uint8 decimals, uint8 expected);
    error BadGate(address gate);
    error MaxOpenTooShort(uint256 maxOpen, uint256 longestSettlement);

    function run() external returns (SapperBoost boost) {
        address gate = _envOr("GATE", address(0));
        if (gate == address(0)) {
            gate = vm.parseJsonAddress(vm.readFile(_deploymentFile(".json")), ".SapperSettlementGate");
        }
        return deploy(
            _envAddress("SAPR_TOKEN"),
            gate,
            _envOr("BOOST_NOTICE", uint256(7 days)),
            _envOr("BOOST_EXIT_WINDOW", uint256(3 days)),
            _envOr("BOOST_MAX_OPEN", uint256(120 days))
        );
    }

    function deploy(address token, address gate, uint256 notice, uint256 exitWindow, uint256 maxOpen)
        public
        returns (SapperBoost boost)
    {
        if (token.code.length == 0) revert BadToken(token);
        uint8 decimals = IERC20Metadata(token).decimals();
        if (decimals != SAPR_DECIMALS) revert WrongDecimals(token, decimals, SAPR_DECIMALS);
        // Fails here, before anything is deployed, if the gate does not answer the reads SapperBoost makes.
        if (gate.code.length == 0 || ISapperFindings(gate).finding(bytes32(0)).status != 0) revert BadGate(gate);
        address scope = ISapperFindings(gate).scope();
        if (scope.code.length == 0 || ISapperControl(scope).controls(address(0), address(0))) revert BadGate(gate);
        // Anyone may release a checkpoint older than maxOpen that never settled, so a shorter one
        // would let boosters leave a finding the gate can still settle.
        uint256 longest = _longestSettlement(gate);
        if (maxOpen < longest) revert MaxOpenTooShort(maxOpen, longest);

        vm.startBroadcast();
        boost = new SapperBoost(token, gate, notice, exitWindow, maxOpen);
        vm.stopBroadcast();

        string memory k = "boost";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "block", block.number);
        vm.serializeAddress(k, "saprToken", token);
        vm.serializeAddress(k, "gate", gate);
        vm.serializeUint(k, "notice", notice);
        vm.serializeUint(k, "exitWindow", exitWindow);
        vm.serializeUint(k, "maxOpen", maxOpen);
        vm.createDir(_deployments(), true);
        vm.writeJson(vm.serializeAddress(k, "SapperBoost", address(boost)), _deploymentFile(".boost.json"));

        string memory args = string.concat(
            vm.toString(token),
            " ",
            vm.toString(gate),
            " ",
            vm.toString(notice),
            " ",
            vm.toString(exitWindow),
            " ",
            vm.toString(maxOpen)
        );
        console.log("SapperBoost", address(boost));
        console.log(
            string.concat(
                "verify: forge verify-contract ",
                vm.toString(address(boost)),
                " src/SapperBoost.sol:SapperBoost --chain ",
                vm.toString(block.chainid),
                " --verifier sourcify --constructor-args $(cast abi-encode 'constructor(address,address,uint256,uint256,uint256)' ",
                args,
                ")"
            )
        );
    }

    function _longestSettlement(address gate) private view returns (uint256) {
        SapperSettlementGate g = SapperSettlementGate(gate);
        try g.MAX_RATING_WINDOW() returns (uint64 rating) {
            return uint256(rating) + g.MAX_REVIEW_WINDOW() + g.MAX_SETTLE_GRACE();
        } catch {
            return LONGEST_SETTLEMENT;
        }
    }
}
