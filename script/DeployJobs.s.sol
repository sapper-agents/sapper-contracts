// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SapperJobs} from "../src/SapperJobs.sol";

/// @notice Deploys SapperJobs on any chain and writes deployments/<name>.jobs.json.
/// Required env: PROVIDER (the hot key that signs submissions; never the treasury). EVALUATOR and TREASURY
/// (which receives every completed job's budget) default to the keeper and the treasury in
/// deployments/<name>.json and are required without that file.
/// Optional env: PAYMENT_TOKEN (required except on Elysium, where it defaults to bridged USDC),
/// HOME_CHAIN_ID (when set, the script refuses to run on any other chain), DEPLOYMENT_NAME (the suite's
/// file name, default the chain id). startBlock is the RPC height when the script ran, at or before the
/// deploy block; on Arbitrum Orbit chains block.number inside the EVM is the parent chain's.
contract DeployJobs is Script {
    uint256 constant ELYSIUM = 99901;
    address constant ELYSIUM_USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    error WrongChain(uint256 expected, uint256 actual);
    error NoPaymentToken(uint256 chainId);
    error NotAToken(address token);
    error ProviderIsTreasury();

    function run() external returns (SapperJobs jobs) {
        uint256 home = vm.envOr("HOME_CHAIN_ID", block.chainid);
        if (home != block.chainid) revert WrongChain(home, block.chainid);
        address token = vm.envOr("PAYMENT_TOKEN", block.chainid == ELYSIUM ? ELYSIUM_USDC : address(0));
        if (token == address(0)) revert NoPaymentToken(block.chainid);
        if (token.code.length == 0) revert NotAToken(token);
        address provider = vm.envAddress("PROVIDER");
        string memory suite = vm.exists(_path(".json")) ? vm.readFile(_path(".json")) : "";
        address evaluator = _setting("EVALUATOR", suite, ".keeper");
        address treasury = _setting("TREASURY", suite, ".treasury");
        if (provider == treasury) revert ProviderIsTreasury();

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        jobs = new SapperJobs(IERC20(token), provider, evaluator, treasury);
        vm.stopBroadcast();

        string memory k = "jobs";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", vm.getBlockNumber());
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "paymentToken", token);
        vm.serializeUint(k, "decimals", IERC20Metadata(token).decimals());
        vm.serializeAddress(k, "provider", provider);
        vm.serializeAddress(k, "evaluator", evaluator);
        vm.serializeAddress(k, "treasury", treasury);
        string memory json = vm.serializeAddress(k, "SapperJobs", address(jobs));
        vm.createDir(string.concat(vm.projectRoot(), "/deployments"), true);
        vm.writeJson(json, _path(".jobs.json"));
    }

    function _setting(string memory name, string memory suite, string memory key) private view returns (address) {
        if (bytes(suite).length == 0) return vm.envAddress(name);
        return vm.envOr(name, vm.parseJsonAddress(suite, key));
    }

    function _path(string memory suffix) private view returns (string memory) {
        string memory name = vm.envOr("DEPLOYMENT_NAME", vm.toString(block.chainid));
        return string.concat(vm.projectRoot(), "/deployments/", name, suffix);
    }
}
