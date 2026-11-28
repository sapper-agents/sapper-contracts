// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice ERC-8183 (Agentic Commerce) job escrow for hiring Sapper. A client opens a job naming
/// Sapper's provider and evaluator, funds it in the payment token, Sapper submits the deliverable
/// and the evaluator completes (the full budget goes to Sapper's treasury) or rejects (refunds the client).
///
/// Deliberately small: one payment token, no hooks, no platform or evaluator fee, no owner, no
/// pause and no upgrade path. Once a job reaches its expiry the refund is its only exit: submit
/// and complete revert from that moment and anyone may call claimRefund.
///
/// One deviation from ERC-8183, which pays the provider on complete: the provider is a hot key that
/// only signs submissions, so complete forwards the provider's payment to the immutable treasury.
/// PaymentReleased still names the provider; PaymentForwarded names the treasury that received it.
contract SapperJobs is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum JobStatus {
        Open,
        Funded,
        Submitted,
        Completed,
        Rejected,
        Expired
    }

    /// @dev Field order of the ERC-8183 reference implementation's getJob.
    struct Job {
        uint256 id;
        address client;
        address provider;
        address evaluator;
        string description;
        uint256 budget;
        uint256 expiredAt;
        JobStatus status;
        address hook;
    }

    struct Record {
        address client;
        uint64 expiredAt;
        JobStatus status;
        address provider;
        uint256 budget;
        string description;
    }

    IERC20 public immutable paymentToken;
    address public immutable provider;
    address public immutable evaluator;
    address public immutable treasury;

    uint256 public jobCounter;
    mapping(uint256 => Record) private _jobs;

    event JobCreated(
        uint256 indexed jobId,
        address indexed client,
        address indexed provider,
        address evaluator,
        uint256 expiredAt,
        address hook
    );
    event ProviderSet(uint256 indexed jobId, address indexed provider);
    event BudgetSet(uint256 indexed jobId, uint256 amount);
    event JobFunded(uint256 indexed jobId, address indexed client, uint256 amount);
    event JobSubmitted(uint256 indexed jobId, address indexed provider, bytes32 deliverable);
    event JobCompleted(uint256 indexed jobId, address indexed evaluator, bytes32 reason);
    event JobRejected(uint256 indexed jobId, address indexed rejector, bytes32 reason);
    event JobExpired(uint256 indexed jobId);
    event PaymentReleased(uint256 indexed jobId, address indexed provider, uint256 amount);
    event PaymentForwarded(uint256 indexed jobId, address indexed treasury, uint256 amount);
    event Refunded(uint256 indexed jobId, address indexed client, uint256 amount);

    error ZeroAddress();
    error ProviderIsEvaluator();
    error InvalidJob();
    error WrongStatus();
    error Unauthorized();
    error WrongProvider();
    error WrongEvaluator();
    error HooksUnsupported();
    error BadExpiry();
    error PastExpiry();
    error NotExpired();
    error ZeroBudget();
    error ProviderNotSet();
    error BudgetMismatch();
    error ShortTransfer();

    constructor(IERC20 paymentToken_, address provider_, address evaluator_, address treasury_) {
        if (
            address(paymentToken_) == address(0) || provider_ == address(0) || evaluator_ == address(0)
                || treasury_ == address(0)
        ) revert ZeroAddress();
        if (provider_ == evaluator_) revert ProviderIsEvaluator();
        paymentToken = paymentToken_;
        provider = provider_;
        evaluator = evaluator_;
        treasury = treasury_;
    }

    /// @param provider_ Sapper's provider, or zero to name it later with setProvider.
    /// @param evaluator_ Must be Sapper's evaluator.
    /// @param hook Must be zero: this escrow runs no hooks.
    function createJob(
        address provider_,
        address evaluator_,
        uint256 expiredAt,
        string calldata description,
        address hook
    ) external returns (uint256 jobId) {
        if (evaluator_ == address(0)) revert ZeroAddress();
        if (evaluator_ != evaluator) revert WrongEvaluator();
        if (provider_ != address(0) && provider_ != provider) revert WrongProvider();
        if (hook != address(0)) revert HooksUnsupported();
        if (expiredAt <= block.timestamp || expiredAt > type(uint64).max) revert BadExpiry();

        jobId = ++jobCounter;
        Record storage j = _jobs[jobId];
        j.client = msg.sender;
        j.expiredAt = uint64(expiredAt);
        j.provider = provider_;
        j.description = description;
        emit JobCreated(jobId, msg.sender, provider_, evaluator_, expiredAt, address(0));
    }

    function setProvider(uint256 jobId, address provider_) external {
        _setProvider(jobId, provider_);
    }

    function setProvider(uint256 jobId, address provider_, bytes calldata) external {
        _setProvider(jobId, provider_);
    }

    function setBudget(uint256 jobId, uint256 amount, bytes calldata) external {
        Record storage j = _expect(jobId, JobStatus.Open);
        if (msg.sender != j.client && msg.sender != j.provider) revert Unauthorized();
        j.budget = amount;
        emit BudgetSet(jobId, amount);
    }

    function fund(uint256 jobId, uint256 expectedBudget, bytes calldata) external nonReentrant {
        _fund(jobId, expectedBudget);
    }

    /// @notice fund, with an EIP-2612 permit for exactly the budget in place of a prior approve.
    function fundWithPermit(uint256 jobId, uint256 expectedBudget, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
        nonReentrant
    {
        // A permit submitted by someone else first still leaves the allowance, so its failure is not fatal.
        try IERC20Permit(address(paymentToken)).permit(msg.sender, address(this), expectedBudget, deadline, v, r, s) {}
            catch {}
        _fund(jobId, expectedBudget);
    }

    /// @param deliverable Reference to the delivered work: for Sapper, the hash of the sealed report.
    function submit(uint256 jobId, bytes32 deliverable, bytes calldata) external {
        Record storage j = _expect(jobId, JobStatus.Funded);
        if (msg.sender != j.provider) revert Unauthorized();
        if (block.timestamp >= j.expiredAt) revert PastExpiry();
        j.status = JobStatus.Submitted;
        emit JobSubmitted(jobId, msg.sender, deliverable);
    }

    function complete(uint256 jobId, bytes32 reason, bytes calldata) external nonReentrant {
        Record storage j = _expect(jobId, JobStatus.Submitted);
        if (msg.sender != evaluator) revert Unauthorized();
        if (block.timestamp >= j.expiredAt) revert PastExpiry();
        j.status = JobStatus.Completed;
        paymentToken.safeTransfer(treasury, j.budget);
        emit JobCompleted(jobId, msg.sender, reason);
        emit PaymentReleased(jobId, j.provider, j.budget);
        emit PaymentForwarded(jobId, treasury, j.budget);
    }

    /// @notice The client rejects an Open job; the evaluator rejects a Funded or Submitted one,
    /// which refunds the client in full.
    function reject(uint256 jobId, bytes32 reason, bytes calldata) external nonReentrant {
        Record storage j = _record(jobId);
        JobStatus s = j.status;
        if (s == JobStatus.Open) {
            if (msg.sender != j.client) revert Unauthorized();
        } else if (s == JobStatus.Funded || s == JobStatus.Submitted) {
            if (msg.sender != evaluator) revert Unauthorized();
        } else {
            revert WrongStatus();
        }
        j.status = JobStatus.Rejected;
        if (s != JobStatus.Open) _refund(jobId, j);
        emit JobRejected(jobId, msg.sender, reason);
    }

    /// @notice Refunds a Funded or Submitted job once it has expired. Anyone may call.
    function claimRefund(uint256 jobId) external nonReentrant {
        Record storage j = _record(jobId);
        if (j.status != JobStatus.Funded && j.status != JobStatus.Submitted) revert WrongStatus();
        if (block.timestamp < j.expiredAt) revert NotExpired();
        j.status = JobStatus.Expired;
        _refund(jobId, j);
        emit JobExpired(jobId);
    }

    function getJob(uint256 jobId) external view returns (Job memory job) {
        Record storage j = _jobs[jobId];
        if (j.client == address(0)) return job;
        return Job(jobId, j.client, j.provider, evaluator, j.description, j.budget, j.expiredAt, j.status, address(0));
    }

    function _setProvider(uint256 jobId, address provider_) private {
        Record storage j = _expect(jobId, JobStatus.Open);
        if (msg.sender != j.client) revert Unauthorized();
        if (j.provider != address(0)) revert WrongStatus();
        if (provider_ == address(0)) revert ZeroAddress();
        if (provider_ != provider) revert WrongProvider();
        j.provider = provider_;
        emit ProviderSet(jobId, provider_);
    }

    function _fund(uint256 jobId, uint256 expectedBudget) private {
        Record storage j = _expect(jobId, JobStatus.Open);
        if (msg.sender != j.client) revert Unauthorized();
        if (j.provider == address(0)) revert ProviderNotSet();
        if (j.budget == 0) revert ZeroBudget();
        if (j.budget != expectedBudget) revert BudgetMismatch();
        if (block.timestamp >= j.expiredAt) revert PastExpiry();
        j.status = JobStatus.Funded;
        uint256 before = paymentToken.balanceOf(address(this));
        paymentToken.safeTransferFrom(msg.sender, address(this), expectedBudget);
        if (paymentToken.balanceOf(address(this)) - before != expectedBudget) revert ShortTransfer();
        emit JobFunded(jobId, msg.sender, expectedBudget);
    }

    function _refund(uint256 jobId, Record storage j) private {
        paymentToken.safeTransfer(j.client, j.budget);
        emit Refunded(jobId, j.client, j.budget);
    }

    function _record(uint256 jobId) private view returns (Record storage j) {
        j = _jobs[jobId];
        if (j.client == address(0)) revert InvalidJob();
    }

    function _expect(uint256 jobId, JobStatus status) private view returns (Record storage j) {
        j = _record(jobId);
        if (j.status != status) revert WrongStatus();
    }
}
