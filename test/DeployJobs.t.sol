// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DeployJobs} from "../script/DeployJobs.s.sol";
import {SapperJobs} from "../src/SapperJobs.sol";
import {MockUSDG} from "./mocks/Mocks.sol";
import {ScriptEnv, PrefixedJobs} from "./ScriptEnv.sol";

contract DeployJobsTest is ScriptEnv {
    address constant ELYSIUM_USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    address provider = makeAddr("provider");
    address evaluator = makeAddr("evaluator");
    address treasury = makeAddr("treasury");

    function _script(string memory dir) internal returns (PrefixedJobs script, string memory p) {
        p = _isolated(dir);
        _setEnv(p, "PROVIDER", vm.toString(provider));
        _setEnv(p, "EVALUATOR", vm.toString(evaluator));
        _setEnv(p, "TREASURY", vm.toString(treasury));
        script = new PrefixedJobs(p);
    }

    /// A deploy meant for Elysium used to go through on whatever chain the RPC pointed at.
    function test_runsOnlyOnElysiumUnlessToldOtherwise() public {
        (PrefixedJobs script, string memory p) = _script("deploy-jobs/default-chain");
        _setEnv(p, "PAYMENT_TOKEN", vm.toString(address(new MockUSDG())));
        vm.expectRevert(abi.encodeWithSelector(DeployJobs.WrongChain.selector, 99901, block.chainid));
        script.run();
    }

    function test_deploysOnTheChainItIsToldIsHome() public {
        (PrefixedJobs script, string memory p) = _script("deploy-jobs/local");
        address token = address(new MockUSDG());
        _setEnv(p, "PAYMENT_TOKEN", vm.toString(token));
        _setEnv(p, "HOME_CHAIN_ID", vm.toString(block.chainid));
        SapperJobs jobs = script.run();
        assertEq(address(jobs.paymentToken()), token);
        assertEq(jobs.provider(), provider);
        assertEq(jobs.evaluator(), evaluator);
        assertEq(jobs.treasury(), treasury);

        string memory json = _readDeployment("deploy-jobs/local", "31337.jobs.json");
        assertEq(vm.parseJsonAddress(json, ".SapperJobs"), address(jobs));
        assertEq(vm.parseJsonUint(json, ".chainId"), block.chainid);
    }

    function test_onElysiumItPaysInElysiumUsdcByDefault() public {
        vm.chainId(99901);
        deployCodeTo("Mocks.sol:MockUSDG", ELYSIUM_USDC);
        (PrefixedJobs script,) = _script("deploy-jobs/elysium");
        assertEq(address(script.run().paymentToken()), ELYSIUM_USDC);
    }
}
