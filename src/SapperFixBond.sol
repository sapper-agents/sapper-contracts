// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Severity} from "./interfaces/ISapperBountyPot.sol";
import {SapperSettlementGate} from "./SapperSettlementGate.sol";

interface IHolderRewards {
    function claimRewards(address to) external returns (uint256 amount);
}

/// @notice A client locks tokens behind a public promise: confirmed findings on its contracts are
/// fixed within a deadline it picked. The verifier posts each fix once a replay has proven it; a
/// fix inside the deadline is recorded as kept, a late one forfeits part of the bond to the treasury.
/// @dev Nothing here knows about a finding until it is resolved. A forfeit is computed in the same
/// transaction that records the fix, or the exit, so the contract never holds or shows a pending
/// one, and an exit takes the same notice whatever the client has open. The owner can set the
/// verifier and the treasury and nothing else; the verifier can only cite findings the settlement
/// gate has on record for the bonded client.
contract SapperFixBond is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Outcome {
        None,
        Kept,
        Missed,
        LeftOpen
    }

    /// @dev `deadline` is the Critical deadline; High gets twice as long and Medium four times.
    /// The promise covers findings disclosed from `since` until COVER_TAIL after `exitRequestedAt`.
    struct Bond {
        uint128 amount;
        uint32 deadline;
        uint64 since;
        uint64 exitRequestedAt;
    }

    /// @dev Kept for the life of the address, so leaving and bonding again does not clear it.
    struct Record {
        uint32 kept;
        uint32 missed;
    }

    uint256 public constant BPS = 10_000;
    uint256 public constant FORFEIT_STEP_BPS = 1_000;
    uint256 public constant FORFEIT_CAP_BPS = 5_000;
    uint64 public constant EXIT_NOTICE = 14 days;
    /// @dev A claim is public before its finding is rated and disclosed. The promise keeps covering
    /// findings this long into the notice, so giving notice when a claim appears does not escape it.
    uint64 public constant COVER_TAIL = 7 days;
    /// @dev How long the verifier has to settle a matured exit before the client can take the
    /// whole bond alone, so a verifier that stops answering cannot hold a bond.
    uint64 public constant EXIT_GRACE = 3 days;

    IERC20 public immutable token;
    SapperSettlementGate public immutable gate;

    address public verifier;
    address public treasury;
    uint256 public totalBonded;

    mapping(bytes32 findingId => Outcome) public outcomeOf;
    mapping(address client => Record) public recordOf;
    mapping(address client => Bond) private _bonds;

    event Bonded(address indexed client, uint256 amount, uint32 deadline, uint64 since);
    event BondAdded(address indexed client, uint256 amount, uint256 total);
    event PromiseKept(
        address indexed client, bytes32 indexed findingId, uint64 disclosedAt, uint64 fixedAt, uint64 deadline
    );
    event PromiseMissed(
        address indexed client,
        bytes32 indexed findingId,
        uint64 disclosedAt,
        uint64 fixedAt,
        uint64 deadline,
        uint256 forfeited
    );
    event LeftOpen(
        address indexed client, bytes32 indexed findingId, uint64 disclosedAt, uint64 deadline, uint256 forfeited
    );
    event ExitRequested(address indexed client, uint64 exitAt);
    event Exited(address indexed client, uint256 returned, uint256 forfeited);
    event TokenRewardsClaimed(address indexed to, uint256 amount);
    event VerifierSet(address verifier);
    event TreasurySet(address treasury);

    error ZeroAddress();
    error BadAmount();
    error BadDeadline(uint32 deadline);
    error BondExists();
    error NoBond(address client);
    error ExitPending();
    error NoExitPending();
    error NoticeRunning(uint64 exitAt);
    error NotVerifier();
    error AlreadyRecorded(bytes32 findingId);
    error NotOnRecord(bytes32 findingId);
    error NoPromise(Severity severity);
    error BadTimes();
    error NotCovered(bytes32 findingId);
    error BadInput();
    error RewardTransferFailed();
    error NoRenounce();

    modifier onlyVerifier() {
        if (msg.sender != verifier) revert NotVerifier();
        _;
    }

    constructor(address token_, address gate_, address verifier_, address treasury_, address owner_)
        Ownable(owner_)
    {
        if (token_ == address(0) || gate_ == address(0) || verifier_ == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        token = IERC20(token_);
        gate = SapperSettlementGate(gate_);
        verifier = verifier_;
        treasury = treasury_;
        emit VerifierSet(verifier_);
        emit TreasurySet(treasury_);
    }

    /// @notice Locks `amount` behind a Critical deadline of 24 hours, 72 hours or 7 days. The promise
    /// covers findings disclosed from now on.
    function bond(uint256 amount, uint32 deadline) external nonReentrant {
        if (deadline != 24 hours && deadline != 72 hours && deadline != 7 days) revert BadDeadline(deadline);
        Bond storage b = _bonds[msg.sender];
        if (b.amount != 0 || b.exitRequestedAt != 0) revert BondExists();
        uint256 received = _pull(amount);
        b.amount = uint128(received);
        b.deadline = deadline;
        b.since = uint64(block.timestamp);
        emit Bonded(msg.sender, received, deadline, b.since);
    }

    function add(uint256 amount) external nonReentrant {
        Bond storage b = _active(msg.sender);
        if (b.exitRequestedAt != 0) revert ExitPending();
        uint256 received = _pull(amount);
        b.amount += uint128(received);
        emit BondAdded(msg.sender, received, b.amount);
    }

    /// @notice Starts the exit notice. It is the same for every bond and cannot be shortened or
    /// cancelled. Findings disclosed in its first 7 days are still covered; later ones are not.
    function requestExit() external {
        Bond storage b = _active(msg.sender);
        if (b.exitRequestedAt != 0) revert ExitPending();
        b.exitRequestedAt = uint64(block.timestamp);
        emit ExitRequested(msg.sender, b.exitRequestedAt + EXIT_NOTICE);
    }

    /// @notice Records a proven fix. Inside the deadline nothing moves; past it the bond forfeits 10%,
    /// plus 10% for each further deadline that elapsed, to at most 50%.
    function recordFix(bytes32 findingId, uint64 disclosedAt, uint64 fixedAt) external onlyVerifier nonReentrant {
        if (fixedAt < disclosedAt || fixedAt > block.timestamp) revert BadTimes();
        (address client, Bond storage b, uint64 deadline) = _cite(findingId, disclosedAt);
        uint256 bps = forfeitBps(fixedAt - disclosedAt, deadline);
        if (bps == 0) {
            outcomeOf[findingId] = Outcome.Kept;
            ++recordOf[client].kept;
            emit PromiseKept(client, findingId, disclosedAt, fixedAt, deadline);
            return;
        }
        outcomeOf[findingId] = Outcome.Missed;
        ++recordOf[client].missed;
        uint256 forfeited = _forfeit(b, bps);
        emit PromiseMissed(client, findingId, disclosedAt, fixedAt, deadline, forfeited);
    }

    /// @notice Ends a bond whose notice has run out. Each covered finding still without a recorded
    /// fix counts as a miss measured to this moment, never less than one step.
    function settleExit(address client, bytes32[] calldata open, uint64[] calldata disclosedAt)
        external
        onlyVerifier
        nonReentrant
    {
        if (open.length != disclosedAt.length) revert BadInput();
        Bond storage b = _matured(client, 0);
        uint256 forfeited;
        for (uint256 i; i < open.length; ++i) {
            if (disclosedAt[i] > block.timestamp) revert BadTimes();
            (address cited,, uint64 deadline) = _cite(open[i], disclosedAt[i]);
            if (cited != client) revert NotCovered(open[i]);
            uint256 bps = forfeitBps(block.timestamp - disclosedAt[i], deadline);
            if (bps == 0) bps = FORFEIT_STEP_BPS;
            outcomeOf[open[i]] = Outcome.LeftOpen;
            ++recordOf[client].missed;
            uint256 part = _forfeit(b, bps);
            forfeited += part;
            emit LeftOpen(client, open[i], disclosedAt[i], deadline, part);
        }
        _release(client, b, forfeited);
    }

    /// @notice The client's own way out when the verifier has not settled the exit in time.
    function withdraw() external nonReentrant {
        _release(msg.sender, _matured(msg.sender, EXIT_GRACE), 0);
    }

    /// @notice Sends any holder rewards the token accrued to this contract, and any native balance
    /// it holds, to the owner. Bonded tokens are untouched.
    function claimTokenRewards() external nonReentrant returns (uint256 amount) {
        address to = owner();
        amount = IHolderRewards(address(token)).claimRewards(to);
        uint256 held = address(this).balance;
        if (held != 0) {
            (bool ok,) = to.call{value: held}("");
            if (!ok) revert RewardTransferFailed();
            amount += held;
        }
        emit TokenRewardsClaimed(to, amount);
    }

    function setVerifier(address verifier_) external onlyOwner {
        if (verifier_ == address(0)) revert ZeroAddress();
        verifier = verifier_;
        emit VerifierSet(verifier_);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @dev Holder rewards go to the owner, so there must always be one.
    function renounceOwnership() public view override onlyOwner {
        revert NoRenounce();
    }

    function bondOf(address client) external view returns (Bond memory) {
        return _bonds[client];
    }

    /// @notice When a requested exit can be settled; zero when none is pending.
    function exitAt(address client) external view returns (uint64) {
        uint64 requested = _bonds[client].exitRequestedAt;
        return requested == 0 ? 0 : requested + EXIT_NOTICE;
    }

    /// @notice The deadline a bond with Critical deadline `critical` gives a finding of `severity`.
    function deadlineFor(uint32 critical, Severity severity) public pure returns (uint64) {
        if (severity == Severity.Critical) return critical;
        if (severity == Severity.High) return uint64(critical) * 2;
        if (severity == Severity.Medium) return uint64(critical) * 4;
        revert NoPromise(severity);
    }

    function forfeitBps(uint256 elapsed, uint256 deadline) public pure returns (uint256 bps) {
        if (elapsed <= deadline) return 0;
        bps = (elapsed / deadline) * FORFEIT_STEP_BPS;
        if (bps > FORFEIT_CAP_BPS) bps = FORFEIT_CAP_BPS;
    }

    /// @dev A finding counts once the gate shows it was confirmed and rated and its severity can no
    /// longer change: paid, past its review window, or expired after rating.
    function _cite(bytes32 findingId, uint64 disclosedAt)
        private
        view
        returns (address client, Bond storage b, uint64 deadline)
    {
        if (outcomeOf[findingId] != Outcome.None) revert AlreadyRecorded(findingId);
        SapperSettlementGate.Finding memory f = gate.finding(findingId);
        SapperSettlementGate.Status s = f.status;
        bool closed = s == SapperSettlementGate.Status.Settled || s == SapperSettlementGate.Status.Expired
            || (s == SapperSettlementGate.Status.Review && block.timestamp >= f.reviewEndsAt);
        if (f.rootCauseHash == 0 || !closed) revert NotOnRecord(findingId);
        client = f.client;
        b = _active(client);
        if (disclosedAt < b.since || (b.exitRequestedAt != 0 && disclosedAt >= b.exitRequestedAt + COVER_TAIL)) {
            revert NotCovered(findingId);
        }
        deadline = deadlineFor(b.deadline, f.severity);
    }

    function _active(address client) private view returns (Bond storage b) {
        b = _bonds[client];
        if (b.amount == 0 && b.exitRequestedAt == 0) revert NoBond(client);
    }

    function _matured(address client, uint64 grace) private view returns (Bond storage b) {
        b = _active(client);
        if (b.exitRequestedAt == 0) revert NoExitPending();
        uint64 ready = b.exitRequestedAt + EXIT_NOTICE + grace;
        if (block.timestamp < ready) revert NoticeRunning(ready);
    }

    function _pull(uint256 amount) private returns (uint256 received) {
        if (amount == 0) revert BadAmount();
        uint256 held = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        received = token.balanceOf(address(this)) - held;
        if (received == 0 || received > type(uint128).max) revert BadAmount();
        totalBonded += received;
    }

    function _forfeit(Bond storage b, uint256 bps) private returns (uint256 forfeited) {
        forfeited = uint256(b.amount) * bps / BPS;
        if (forfeited == 0) return 0;
        b.amount -= uint128(forfeited);
        totalBonded -= forfeited;
        token.safeTransfer(treasury, forfeited);
    }

    function _release(address client, Bond storage b, uint256 forfeited) private {
        uint256 returned = b.amount;
        delete _bonds[client];
        totalBonded -= returned;
        if (returned != 0) token.safeTransfer(client, returned);
        emit Exited(client, returned, forfeited);
    }
}
