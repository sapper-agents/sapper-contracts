// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SapperJobs} from "../src/SapperJobs.sol";
import {MockUSDG} from "./mocks/Mocks.sol";

contract SapperJobsTest is Test {
    SapperJobs jobs;
    MockUSDG usdc;

    address provider = makeAddr("provider");
    address evaluator = makeAddr("evaluator");
    address treasury = makeAddr("treasury");
    address client;
    uint256 clientKey;
    address stranger = makeAddr("stranger");

    uint256 constant PRICE = 25e6;
    string constant BRIEF = '{"schema":"sapper-scan/1"}';
    bytes32 constant REPORT = keccak256("sealed report");

    bytes32 constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    function setUp() public {
        usdc = new MockUSDG();
        jobs = new SapperJobs(IERC20(address(usdc)), provider, evaluator, treasury);
        (client, clientKey) = makeAddrAndKey("client");
        usdc.mint(client, 1_000e6);
    }

    function _open(uint256 budget) internal returns (uint256 id) {
        vm.startPrank(client);
        id = jobs.createJob(provider, evaluator, block.timestamp + 1 days, BRIEF, address(0));
        jobs.setBudget(id, budget, "");
        vm.stopPrank();
    }

    function _funded(uint256 budget) internal returns (uint256 id) {
        id = _open(budget);
        vm.startPrank(client);
        usdc.approve(address(jobs), budget);
        jobs.fund(id, budget, "");
        vm.stopPrank();
    }

    function _submitted(uint256 budget) internal returns (uint256 id) {
        id = _funded(budget);
        vm.prank(provider);
        jobs.submit(id, REPORT, "");
    }

    function _status(uint256 id) internal view returns (SapperJobs.JobStatus) {
        return jobs.getJob(id).status;
    }

    function _permit(uint256 value, uint256 deadline) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_TYPEHASH, client, address(jobs), value, usdc.nonces(client), deadline));
        return vm.sign(clientKey, keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), structHash)));
    }

    function test_interfaceMatchesSpec() public pure {
        assertEq(SapperJobs.createJob.selector, bytes4(keccak256("createJob(address,address,uint256,string,address)")));
        assertEq(SapperJobs.setBudget.selector, bytes4(keccak256("setBudget(uint256,uint256,bytes)")));
        assertEq(SapperJobs.fund.selector, bytes4(keccak256("fund(uint256,uint256,bytes)")));
        assertEq(SapperJobs.submit.selector, bytes4(keccak256("submit(uint256,bytes32,bytes)")));
        assertEq(SapperJobs.complete.selector, bytes4(keccak256("complete(uint256,bytes32,bytes)")));
        assertEq(SapperJobs.reject.selector, bytes4(keccak256("reject(uint256,bytes32,bytes)")));
        assertEq(SapperJobs.claimRefund.selector, bytes4(keccak256("claimRefund(uint256)")));
        assertEq(
            SapperJobs.JobCreated.selector, keccak256("JobCreated(uint256,address,address,address,uint256,address)")
        );
        assertEq(SapperJobs.ProviderSet.selector, keccak256("ProviderSet(uint256,address)"));
        assertEq(SapperJobs.BudgetSet.selector, keccak256("BudgetSet(uint256,uint256)"));
        assertEq(SapperJobs.JobFunded.selector, keccak256("JobFunded(uint256,address,uint256)"));
        assertEq(SapperJobs.JobSubmitted.selector, keccak256("JobSubmitted(uint256,address,bytes32)"));
        assertEq(SapperJobs.JobCompleted.selector, keccak256("JobCompleted(uint256,address,bytes32)"));
        assertEq(SapperJobs.JobRejected.selector, keccak256("JobRejected(uint256,address,bytes32)"));
        assertEq(SapperJobs.JobExpired.selector, keccak256("JobExpired(uint256)"));
        assertEq(SapperJobs.PaymentReleased.selector, keccak256("PaymentReleased(uint256,address,uint256)"));
        assertEq(SapperJobs.Refunded.selector, keccak256("Refunded(uint256,address,uint256)"));
        assertEq(SapperJobs.PaymentForwarded.selector, keccak256("PaymentForwarded(uint256,address,uint256)"));
    }

    function test_constructorRejectsBadRoles() public {
        vm.expectRevert(SapperJobs.ZeroAddress.selector);
        new SapperJobs(IERC20(address(0)), provider, evaluator, treasury);
        vm.expectRevert(SapperJobs.ZeroAddress.selector);
        new SapperJobs(IERC20(address(usdc)), address(0), evaluator, treasury);
        vm.expectRevert(SapperJobs.ZeroAddress.selector);
        new SapperJobs(IERC20(address(usdc)), provider, address(0), treasury);
        vm.expectRevert(SapperJobs.ZeroAddress.selector);
        new SapperJobs(IERC20(address(usdc)), provider, evaluator, address(0));
        vm.expectRevert(SapperJobs.ProviderIsEvaluator.selector);
        new SapperJobs(IERC20(address(usdc)), provider, provider, treasury);
    }

    function test_createJob() public {
        uint256 expiry = block.timestamp + 1 days;
        vm.expectEmit(address(jobs));
        emit SapperJobs.JobCreated(1, client, provider, evaluator, expiry, address(0));
        vm.prank(client);
        uint256 id = jobs.createJob(provider, evaluator, expiry, BRIEF, address(0));

        SapperJobs.Job memory j = jobs.getJob(id);
        assertEq(j.id, 1);
        assertEq(j.client, client);
        assertEq(j.provider, provider);
        assertEq(j.evaluator, evaluator);
        assertEq(j.description, BRIEF);
        assertEq(j.budget, 0);
        assertEq(j.expiredAt, expiry);
        assertEq(uint8(j.status), uint8(SapperJobs.JobStatus.Open));
        assertEq(j.hook, address(0));
        assertEq(jobs.jobCounter(), 1);
    }

    function test_createJobRejectsOtherRolesHooksAndPastExpiry() public {
        uint256 expiry = block.timestamp + 1 days;
        vm.startPrank(client);
        vm.expectRevert(SapperJobs.ZeroAddress.selector);
        jobs.createJob(provider, address(0), expiry, BRIEF, address(0));
        vm.expectRevert(SapperJobs.WrongEvaluator.selector);
        jobs.createJob(provider, client, expiry, BRIEF, address(0));
        vm.expectRevert(SapperJobs.WrongProvider.selector);
        jobs.createJob(stranger, evaluator, expiry, BRIEF, address(0));
        vm.expectRevert(SapperJobs.HooksUnsupported.selector);
        jobs.createJob(provider, evaluator, expiry, BRIEF, stranger);
        vm.expectRevert(SapperJobs.BadExpiry.selector);
        jobs.createJob(provider, evaluator, block.timestamp, BRIEF, address(0));
        vm.expectRevert(SapperJobs.BadExpiry.selector);
        jobs.createJob(provider, evaluator, uint256(type(uint64).max) + 1, BRIEF, address(0));
        vm.stopPrank();
    }

    function test_unknownJob() public {
        SapperJobs.Job memory j = jobs.getJob(7);
        assertEq(j.client, address(0));
        assertEq(j.evaluator, address(0));
        vm.expectRevert(SapperJobs.InvalidJob.selector);
        jobs.claimRefund(7);
        vm.expectRevert(SapperJobs.InvalidJob.selector);
        jobs.reject(7, 0, "");
    }

    function test_setProviderLater() public {
        vm.startPrank(client);
        uint256 a = jobs.createJob(address(0), evaluator, block.timestamp + 1 days, BRIEF, address(0));
        uint256 b = jobs.createJob(address(0), evaluator, block.timestamp + 1 days, BRIEF, address(0));
        jobs.setBudget(a, PRICE, "");
        usdc.approve(address(jobs), PRICE);
        vm.expectRevert(SapperJobs.ProviderNotSet.selector);
        jobs.fund(a, PRICE, "");

        vm.expectRevert(SapperJobs.ZeroAddress.selector);
        jobs.setProvider(a, address(0));
        vm.expectRevert(SapperJobs.WrongProvider.selector);
        jobs.setProvider(a, stranger);
        vm.expectEmit(address(jobs));
        emit SapperJobs.ProviderSet(a, provider);
        jobs.setProvider(a, provider);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.setProvider(a, provider);
        jobs.setProvider(b, provider, "");
        vm.stopPrank();

        vm.prank(stranger);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.setProvider(b, provider);
        assertEq(jobs.getJob(b).provider, provider);
    }

    function test_setBudgetByClientOrProvider() public {
        uint256 id = _open(1);
        vm.prank(provider);
        jobs.setBudget(id, PRICE, "");
        assertEq(jobs.getJob(id).budget, PRICE);
        vm.prank(stranger);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.setBudget(id, 1, "");
        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.setBudget(id, 1, "");
    }

    function test_fundWithApprove() public {
        uint256 id = _open(PRICE);
        vm.startPrank(client);
        usdc.approve(address(jobs), PRICE);
        vm.expectEmit(address(jobs));
        emit SapperJobs.JobFunded(id, client, PRICE);
        jobs.fund(id, PRICE, "");
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(jobs)), PRICE);
        assertEq(uint8(_status(id)), uint8(SapperJobs.JobStatus.Funded));

        vm.prank(client);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.setBudget(id, 1, "");
    }

    function test_fundGuards() public {
        uint256 id = _open(PRICE);
        vm.prank(client);
        usdc.approve(address(jobs), type(uint256).max);

        vm.prank(stranger);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.fund(id, PRICE, "");

        // The client funds only the budget it expects, so a budget changed underneath it does not pull more.
        vm.prank(provider);
        jobs.setBudget(id, PRICE * 2, "");
        vm.prank(client);
        vm.expectRevert(SapperJobs.BudgetMismatch.selector);
        jobs.fund(id, PRICE, "");

        vm.prank(client);
        jobs.setBudget(id, 0, "");
        vm.prank(client);
        vm.expectRevert(SapperJobs.ZeroBudget.selector);
        jobs.fund(id, 0, "");

        vm.prank(client);
        jobs.setBudget(id, PRICE, "");
        vm.warp(block.timestamp + 1 days);
        vm.prank(client);
        vm.expectRevert(SapperJobs.PastExpiry.selector);
        jobs.fund(id, PRICE, "");
    }

    function test_fundWithPermit() public {
        uint256 id = _open(PRICE);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(PRICE, deadline);
        vm.prank(client);
        jobs.fundWithPermit(id, PRICE, deadline, v, r, s);
        assertEq(usdc.balanceOf(address(jobs)), PRICE);
        assertEq(usdc.allowance(client, address(jobs)), 0);
        assertEq(uint8(_status(id)), uint8(SapperJobs.JobStatus.Funded));
    }

    function test_fundWithPermitSurvivesFrontRunPermit() public {
        uint256 id = _open(PRICE);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(PRICE, deadline);
        vm.prank(stranger);
        usdc.permit(client, address(jobs), PRICE, deadline, v, r, s);
        vm.prank(client);
        jobs.fundWithPermit(id, PRICE, deadline, v, r, s);
        assertEq(usdc.balanceOf(address(jobs)), PRICE);
    }

    function test_fundWithPermitIsClientOnly() public {
        uint256 id = _open(PRICE);
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _permit(PRICE, deadline);
        vm.prank(stranger);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.fundWithPermit(id, PRICE, deadline, v, r, s);
    }

    function test_submitIsProviderOnlyWhileFunded() public {
        uint256 id = _open(PRICE);
        vm.prank(provider);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.submit(id, REPORT, "");

        id = _funded(PRICE);
        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.submit(id, REPORT, "");
        vm.expectEmit(address(jobs));
        emit SapperJobs.JobSubmitted(id, provider, REPORT);
        vm.prank(provider);
        jobs.submit(id, REPORT, "");
        vm.prank(provider);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.submit(id, REPORT, "");
    }

    // The provider's payment goes straight to the treasury: the provider key never holds a budget.
    function test_completeForwardsTheBudgetToTheTreasury() public {
        uint256 id = _submitted(PRICE);
        bytes32 reason = keccak256("attestation");
        vm.expectEmit(address(jobs));
        emit SapperJobs.JobCompleted(id, evaluator, reason);
        vm.expectEmit(address(jobs));
        emit SapperJobs.PaymentReleased(id, provider, PRICE);
        vm.expectEmit(address(jobs));
        emit SapperJobs.PaymentForwarded(id, treasury, PRICE);
        vm.prank(evaluator);
        jobs.complete(id, reason, "");
        assertEq(usdc.balanceOf(treasury), PRICE);
        assertEq(usdc.balanceOf(provider), 0);
        assertEq(usdc.balanceOf(address(jobs)), 0);
        assertEq(uint8(_status(id)), uint8(SapperJobs.JobStatus.Completed));

        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.complete(id, reason, "");
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.claimRefund(id);
    }

    function test_completeNeedsSubmission() public {
        uint256 id = _funded(PRICE);
        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.complete(id, 0, "");
    }

    function test_rejectOpenByClientOnly() public {
        uint256 id = _open(PRICE);
        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.reject(id, 0, "");
        vm.expectEmit(address(jobs));
        emit SapperJobs.JobRejected(id, client, "changed my mind");
        vm.prank(client);
        jobs.reject(id, "changed my mind", "");
        assertEq(uint8(_status(id)), uint8(SapperJobs.JobStatus.Rejected));
        assertEq(usdc.balanceOf(client), 1_000e6);
    }

    function test_rejectFundedOrSubmittedByEvaluatorRefunds() public {
        uint256 a = _funded(PRICE);
        uint256 b = _submitted(PRICE);
        assertEq(usdc.balanceOf(client), 1_000e6 - 2 * PRICE);

        for (uint256 i; i < 2; ++i) {
            uint256 id = i == 0 ? a : b;
            vm.prank(client);
            vm.expectRevert(SapperJobs.Unauthorized.selector);
            jobs.reject(id, 0, "");
            vm.prank(provider);
            vm.expectRevert(SapperJobs.Unauthorized.selector);
            jobs.reject(id, 0, "");
            vm.expectEmit(address(jobs));
            emit SapperJobs.Refunded(id, client, PRICE);
            vm.expectEmit(address(jobs));
            emit SapperJobs.JobRejected(id, evaluator, "no-verdict");
            vm.prank(evaluator);
            jobs.reject(id, "no-verdict", "");
            assertEq(uint8(_status(id)), uint8(SapperJobs.JobStatus.Rejected));
        }
        assertEq(usdc.balanceOf(client), 1_000e6);
        assertEq(usdc.balanceOf(address(jobs)), 0);

        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.reject(a, 0, "");
    }

    function test_claimRefundAfterExpiry() public {
        uint256 a = _funded(PRICE);
        uint256 b = _submitted(PRICE);
        vm.expectRevert(SapperJobs.NotExpired.selector);
        jobs.claimRefund(a);

        vm.warp(block.timestamp + 1 days);
        vm.expectEmit(address(jobs));
        emit SapperJobs.Refunded(a, client, PRICE);
        vm.expectEmit(address(jobs));
        emit SapperJobs.JobExpired(a);
        vm.prank(stranger);
        jobs.claimRefund(a);
        vm.prank(client);
        jobs.claimRefund(b);

        assertEq(usdc.balanceOf(client), 1_000e6);
        assertEq(uint8(_status(a)), uint8(SapperJobs.JobStatus.Expired));
        assertEq(uint8(_status(b)), uint8(SapperJobs.JobStatus.Expired));
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.claimRefund(a);
    }

    function test_openJobHasNothingToRefund() public {
        uint256 id = _open(PRICE);
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(SapperJobs.WrongStatus.selector);
        jobs.claimRefund(id);
    }

    // After expiry only the refund can move the escrow: the provider cannot submit and the evaluator
    // cannot complete, so neither can race the client's claim.
    function test_expiryLeavesOnlyTheRefund() public {
        uint256 a = _funded(PRICE);
        uint256 b = _submitted(PRICE);
        vm.warp(block.timestamp + 1 days);
        vm.prank(provider);
        vm.expectRevert(SapperJobs.PastExpiry.selector);
        jobs.submit(a, REPORT, "");
        vm.prank(evaluator);
        vm.expectRevert(SapperJobs.PastExpiry.selector);
        jobs.complete(b, 0, "");
        jobs.claimRefund(a);
        jobs.claimRefund(b);
        assertEq(usdc.balanceOf(treasury), 0);
        assertEq(usdc.balanceOf(client), 1_000e6);
    }

    // A token-level freeze of the treasury blocks the payout, never the client's refund.
    function test_frozenTreasuryCannotBlockRefund() public {
        uint256 id = _submitted(PRICE);
        usdc.setBlocked(treasury, true);
        vm.prank(evaluator);
        vm.expectRevert(abi.encodeWithSelector(MockUSDG.Blocked.selector, treasury));
        jobs.complete(id, 0, "");
        vm.warp(block.timestamp + 1 days);
        jobs.claimRefund(id);
        assertEq(usdc.balanceOf(client), 1_000e6);
    }

    function testFuzz_onlyEvaluatorCompletes(address caller) public {
        vm.assume(caller != evaluator);
        uint256 id = _submitted(PRICE);
        vm.prank(caller);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.complete(id, 0, "");
        vm.prank(caller);
        vm.expectRevert(SapperJobs.Unauthorized.selector);
        jobs.reject(id, 0, "");
        assertEq(uint8(_status(id)), uint8(SapperJobs.JobStatus.Submitted));
    }

    function testFuzz_refundsCannotBeBlocked(
        uint256 budget,
        uint256 window,
        uint256 late,
        bool submitted,
        address caller
    ) public {
        budget = bound(budget, 1, 1_000e6);
        window = bound(window, 1, 365 days);
        late = bound(late, 0, 3650 days);
        vm.startPrank(client);
        uint256 id = jobs.createJob(provider, evaluator, block.timestamp + window, BRIEF, address(0));
        jobs.setBudget(id, budget, "");
        usdc.approve(address(jobs), budget);
        jobs.fund(id, budget, "");
        vm.stopPrank();
        if (submitted) {
            vm.prank(provider);
            jobs.submit(id, REPORT, "");
        }
        vm.warp(block.timestamp + window + late);

        vm.prank(provider);
        vm.expectRevert();
        jobs.submit(id, REPORT, "");
        vm.prank(evaluator);
        vm.expectRevert();
        jobs.complete(id, 0, "");

        vm.prank(caller);
        jobs.claimRefund(id);
        assertEq(usdc.balanceOf(client), 1_000e6);
        assertEq(usdc.balanceOf(address(jobs)), 0);
        assertEq(usdc.balanceOf(treasury), 0);
    }

    function testFuzz_conservation(uint256[4] memory budgets, uint8 outcomes) public {
        uint256 paid;
        for (uint256 i; i < 4; ++i) {
            uint256 budget = bound(budgets[i], 1, 200e6);
            uint256 id = _submitted(budget);
            uint8 outcome = (outcomes >> (2 * i)) & 3;
            if (outcome == 0) {
                vm.prank(evaluator);
                jobs.complete(id, 0, "");
                paid += budget;
            } else if (outcome == 1) {
                vm.prank(evaluator);
                jobs.reject(id, 0, "");
            }
        }
        uint256 escrowed = usdc.balanceOf(address(jobs));
        assertEq(usdc.balanceOf(treasury), paid);
        assertEq(usdc.balanceOf(provider), 0);
        assertEq(usdc.balanceOf(client) + escrowed + paid, 1_000e6);
        vm.warp(block.timestamp + 1 days);
        for (uint256 id = 1; id <= jobs.jobCounter(); ++id) {
            if (_status(id) == SapperJobs.JobStatus.Submitted) jobs.claimRefund(id);
        }
        assertEq(usdc.balanceOf(address(jobs)), 0);
        assertEq(usdc.balanceOf(client) + paid, 1_000e6);
    }
}
