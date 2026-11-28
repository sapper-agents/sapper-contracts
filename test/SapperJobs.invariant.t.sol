// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SapperJobs} from "../src/SapperJobs.sol";
import {MockUSDG} from "./mocks/Mocks.sol";

contract JobsHandler is Test {
    SapperJobs public jobs;
    MockUSDG public usdc;
    address public provider;
    address public evaluator;

    address[3] public clients = [makeAddr("c0"), makeAddr("c1"), makeAddr("c2")];
    address[3] public outsiders = [makeAddr("o0"), makeAddr("o1"), makeAddr("o2")];
    uint256 public minted;
    uint256 public paid;
    uint256 public refunded;
    uint256 public strayWins;

    constructor(SapperJobs jobs_, MockUSDG usdc_) {
        jobs = jobs_;
        usdc = usdc_;
        provider = jobs_.provider();
        evaluator = jobs_.evaluator();
    }

    // The first job at or after a random offset that is in `status`, so actions rarely miss.
    function _find(uint256 seed, SapperJobs.JobStatus status) internal view returns (uint256, SapperJobs.Job memory j) {
        uint256 n = jobs.jobCounter();
        for (uint256 k; k < n; ++k) {
            uint256 id = (seed % n + k) % n + 1;
            j = jobs.getJob(id);
            if (j.status == status) return (id, j);
        }
        return (0, j);
    }

    function _pick(uint256 seed) internal view returns (uint256 id, SapperJobs.Job memory j) {
        uint256 n = jobs.jobCounter();
        if (n == 0) return (0, j);
        id = bound(seed, 1, n);
        j = jobs.getJob(id);
    }

    function _live(SapperJobs.Job memory j) internal view returns (bool) {
        return block.timestamp < j.expiredAt;
    }

    function create(uint256 c, uint256 window, bool named, uint256 budget) external {
        address client = clients[c % 3];
        vm.startPrank(client);
        uint256 window_ = bound(window, 1 hours, 30 days);
        uint256 id =
            jobs.createJob(named ? provider : address(0), evaluator, block.timestamp + window_, "{}", address(0));
        jobs.setBudget(id, bound(budget, 0, 1e12), "");
        vm.stopPrank();
    }

    function setProvider(uint256 seed) external {
        (uint256 id, SapperJobs.Job memory j) = _find(seed, SapperJobs.JobStatus.Open);
        if (id == 0 || j.provider != address(0)) return;
        vm.prank(j.client);
        jobs.setProvider(id, provider);
    }

    function setBudget(uint256 seed, uint256 amount, bool byProvider) external {
        (uint256 id, SapperJobs.Job memory j) = _find(seed, SapperJobs.JobStatus.Open);
        if (id == 0) return;
        if (byProvider && j.provider == address(0)) return;
        vm.prank(byProvider ? provider : j.client);
        jobs.setBudget(id, bound(amount, 0, 1e12), "");
    }

    function fund(uint256 seed) external {
        (uint256 id, SapperJobs.Job memory j) = _find(seed, SapperJobs.JobStatus.Open);
        if (id == 0 || j.provider == address(0) || j.budget == 0) return;
        if (!_live(j)) return;
        usdc.mint(j.client, j.budget);
        minted += j.budget;
        vm.startPrank(j.client);
        usdc.approve(address(jobs), j.budget);
        jobs.fund(id, j.budget, "");
        vm.stopPrank();
    }

    function submit(uint256 seed, bytes32 deliverable) external {
        (uint256 id, SapperJobs.Job memory j) = _find(seed, SapperJobs.JobStatus.Funded);
        if (id == 0 || !_live(j)) return;
        vm.prank(provider);
        jobs.submit(id, deliverable, "");
    }

    function complete(uint256 seed, bytes32 reason) external {
        (uint256 id, SapperJobs.Job memory j) = _find(seed, SapperJobs.JobStatus.Submitted);
        if (id == 0 || !_live(j)) return;
        vm.prank(evaluator);
        jobs.complete(id, reason, "");
        paid += j.budget;
    }

    function reject(uint256 seed, bytes32 reason) external {
        (uint256 id, SapperJobs.Job memory j) = _pick(seed);
        if (id == 0) return;
        if (j.status == SapperJobs.JobStatus.Open) {
            vm.prank(j.client);
            jobs.reject(id, reason, "");
        } else if (j.status == SapperJobs.JobStatus.Funded || j.status == SapperJobs.JobStatus.Submitted) {
            vm.prank(evaluator);
            jobs.reject(id, reason, "");
            refunded += j.budget;
        }
    }

    function claimRefund(uint256 seed, uint256 who, bool submitted) external {
        (uint256 id, SapperJobs.Job memory j) =
            _find(seed, submitted ? SapperJobs.JobStatus.Submitted : SapperJobs.JobStatus.Funded);
        if (id == 0 || _live(j)) return;
        vm.prank(outsiders[who % 3]);
        jobs.claimRefund(id);
        refunded += j.budget;
    }

    // Anyone other than the job's own roles trying to move a job forward must fail.
    function stray(uint256 seed, uint256 who, uint8 action) external {
        (uint256 id,) = _pick(seed);
        if (id == 0) return;
        address actor = action % 2 == 0 ? outsiders[who % 3] : clients[who % 3];
        vm.startPrank(actor);
        uint8 a = action % 3;
        bool ok;
        if (a == 0) (ok,) = address(jobs).call(abi.encodeCall(SapperJobs.complete, (id, bytes32(0), "")));
        if (a == 1) (ok,) = address(jobs).call(abi.encodeCall(SapperJobs.submit, (id, bytes32(0), "")));
        if (a == 2) {
            SapperJobs.Job memory j = jobs.getJob(id);
            if (j.status != SapperJobs.JobStatus.Open) {
                (ok,) = address(jobs).call(abi.encodeCall(SapperJobs.reject, (id, bytes32(0), "")));
            }
        }
        vm.stopPrank();
        if (ok) strayWins++;
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }

    function clientBalances() external view returns (uint256 sum) {
        for (uint256 i; i < 3; ++i) {
            sum += usdc.balanceOf(clients[i]);
        }
    }
}

contract SapperJobsInvariantTest is Test {
    SapperJobs jobs;
    MockUSDG usdc;
    JobsHandler handler;

    function setUp() public {
        usdc = new MockUSDG();
        jobs = new SapperJobs(IERC20(address(usdc)), makeAddr("provider"), makeAddr("evaluator"), makeAddr("treasury"));
        handler = new JobsHandler(jobs, usdc);
        targetContract(address(handler));
    }

    function _escrowed() internal view returns (uint256 sum) {
        for (uint256 id = 1; id <= jobs.jobCounter(); ++id) {
            SapperJobs.Job memory j = jobs.getJob(id);
            if (j.status == SapperJobs.JobStatus.Funded || j.status == SapperJobs.JobStatus.Submitted) sum += j.budget;
        }
    }

    function invariant_escrowHoldsExactlyOpenBudgets() public view {
        assertEq(usdc.balanceOf(address(jobs)), _escrowed());
    }

    function invariant_everyUnitIsAccountedFor() public view {
        assertEq(usdc.balanceOf(jobs.treasury()), handler.paid());
        assertEq(usdc.balanceOf(jobs.provider()), 0);
        assertEq(handler.clientBalances() + usdc.balanceOf(address(jobs)) + handler.paid(), handler.minted());
        assertEq(handler.minted(), handler.paid() + handler.refunded() + _escrowed());
        assertEq(usdc.balanceOf(jobs.evaluator()), 0);
    }

    function invariant_onlyRolesMoveJobs() public view {
        assertEq(handler.strayWins(), 0);
    }

    function invariant_expiredEscrowIsAlwaysRefundable() public {
        for (uint256 id = 1; id <= jobs.jobCounter(); ++id) {
            SapperJobs.Job memory j = jobs.getJob(id);
            if (block.timestamp < j.expiredAt) continue;
            if (j.status != SapperJobs.JobStatus.Funded && j.status != SapperJobs.JobStatus.Submitted) continue;
            uint256 snap = vm.snapshotState();
            uint256 before = usdc.balanceOf(j.client);
            vm.prank(makeAddr("anyone"));
            jobs.claimRefund(id);
            assertEq(usdc.balanceOf(j.client) - before, j.budget);
            vm.revertToState(snap);
        }
    }
}
