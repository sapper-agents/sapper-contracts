// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ISapperScope} from "./interfaces/ISapperScope.sol";
import {ISapperBountyPot, Severity, priceOf} from "./interfaces/ISapperBountyPot.sol";
import {ISapperCheckerNet, Ruling} from "./interfaces/ISapperCheckerNet.sol";
import {ISapperSettlementGate} from "./interfaces/ISapperSettlementGate.sol";
import {ISapperOperators} from "./interfaces/ISapperOperators.sol";
import {IERC8004Validation} from "./interfaces/IERC8004.sol";

interface IBoostCheckpoint {
    function checkpoint(bytes32 findingId) external;
}

/// @notice Finding lifecycle and the only writer into the bounty pot and the checker net.
/// @dev Claimed -> Confirmed | Rejected (checker consensus) -> Review | Rejected (rate, duplicate)
/// -> Disputed -> Review | Rejected (checker vote, or the resolver when the vote has no quorum)
/// -> Settled (pot). Any open status ends Expired when the pot refunds an expired lock. A claim
/// needs the Breaker's bond for the severity it claims and locks the client's price for that
/// severity provisionally until `ratingWindow` ends; rejection releases it and rating can only
/// lower it. The guardian can pause new claims only; nothing here can stop a client's withdrawal
/// or an expiry refund, and neither an open vote nor an outstanding bond holds either.
/// Bonds are held here in the checker net's stake token and only ever credited, never pushed,
/// from a lifecycle step, so no bond transfer can block one.
contract SapperSettlementGate is ISapperSettlementGate, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Claimed,
        Confirmed,
        Review,
        Disputed,
        Settled,
        Rejected,
        Expired
    }

    struct Finding {
        address target;
        uint64 chainId;
        address client;
        uint64 forkBlock;
        address breakerOperator;
        Status status;
        Severity severity;
        uint64 reviewEndsAt;
        uint256 agentId;
        bytes32 bundleHash;
        bytes32 resultHash;
        bytes32 rootCauseHash;
        address[] workers;
        uint16[] workerBps;
    }

    /// @dev Voting until the checker vote closes. Fallback when fewer than three checkers were
    /// eligible or revealed: only then may the resolver act, until `resolverDeadline`. Voted and
    /// Resolved record who closed it.
    enum DisputeStage {
        None,
        Voting,
        Fallback,
        Voted,
        Resolved
    }

    struct Dispute {
        Severity proposedSeverity;
        DisputeStage stage;
        uint64 resolverDeadline;
        bytes32 duplicateOf;
        bytes32 evidenceHash;
    }

    enum BondStatus {
        None,
        Posted,
        Held,
        Closed
    }

    /// @dev One operator's bond on one finding. `terms` freezes the tier table at posting, so a
    /// later table change never moves an existing bond. `amount` is what is still held: it only
    /// falls, to the lowered tier's bond, until the finding closes and the rest is returned.
    struct Bond {
        address operator;
        Severity severity;
        BondStatus status;
        uint128 amount;
        ISapperBountyPot.Table terms;
    }

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_WORKERS = 16;
    uint8 public constant BASE_CHECKERS = 3;
    uint8 public constant MAX_TIER = 2;
    uint8 public constant CONFIRMED_RESPONSE = 100;
    uint64 public constant MAX_RATING_WINDOW = 30 days;
    uint64 public constant MAX_REVIEW_WINDOW = 30 days;
    uint64 public constant MAX_SETTLE_GRACE = 60 days;
    uint64 public constant MAX_RESOLVER_WINDOW = 14 days;
    /// @notice Gas a settlement must hold when it posts a validation. An agent's first request measured
    /// 198,110, cold, with the reference identity registry and a 100-byte URI; this forwards 1.5 times that.
    uint256 public constant VALIDATION_GAS_FLOOR = 320_000;
    /// @notice Gas a claim must hold when it checkpoints the boost. A checkpoint measured 256,050 with 50
    /// rounds held, fully cold, at 2,465 a round; this forwards about 285,000 under the 63/64 rule.
    uint256 public constant BOOST_GAS_FLOOR = 300_000;

    ISapperScope public immutable scope;
    ISapperBountyPot public immutable pot;
    ISapperCheckerNet public immutable checkerNet;
    IERC8004Validation public immutable validation;
    IERC20 public immutable bondToken;

    address public keeper;
    /// @dev The operator registry: the one caller besides the keeper that may claim, and where each
    /// client opens its contracts to outside operators. Zero closes both.
    address public operators;
    address public guardian;
    address public disputeResolver;
    bool public claimsPaused;
    uint64 public ratingWindow = 7 days;
    uint64 public reviewWindow = 72 hours;
    uint64 public settleGrace = 14 days;
    uint64 public resolverWindow = 3 days;
    string public validationBaseURI;
    /// @notice Optional. When set, every claim checkpoints the contract's boost in the same transaction.
    address public boost;

    /// @dev keccak(client, target, chainId, rootCauseHash) => the finding that first confirmed it.
    mapping(bytes32 => bytes32) public rootCauseFinding;

    /// @dev findingId => ERC-8004 request hash posted on settle (zero if none was posted).
    mapping(bytes32 => bytes32) public validationRequestOf;

    mapping(bytes32 => Finding) private _findings;
    mapping(bytes32 => Dispute) private _disputes;
    mapping(bytes32 => mapping(address => Bond)) private _bonds;

    ISapperBountyPot.Table private _bondTable;
    /// @dev Returned bonds, withdrawable by their operator.
    mapping(address => uint256) public bondCredit;
    /// @dev Slashed bonds not yet sent to the pot's treasury.
    uint256 public slashedBonds;
    /// @dev Every bond posted and not yet returned or slashed.
    uint256 public heldBonds;

    event FindingClaimed(
        bytes32 indexed findingId,
        address indexed target,
        address indexed client,
        uint64 chainId,
        uint64 forkBlock,
        bytes32 bundleHash,
        address breakerOperator,
        uint256 agentId
    );
    event CheckerConsensus(bytes32 indexed findingId, bool confirmed, bytes32 resultHash);
    event FindingRated(
        bytes32 indexed findingId, Severity severity, bytes32 rootCauseHash, uint256 locked, uint64 reviewEndsAt
    );
    event DuplicateRejected(bytes32 indexed findingId, bytes32 indexed original, bytes32 rootCauseHash);
    event FindingDisputed(
        bytes32 indexed findingId, Severity proposedSeverity, bytes32 duplicateOf, bytes32 evidenceHash
    );
    event DisputeEscalated(bytes32 indexed findingId, uint64 resolverDeadline);
    event DisputeVoted(bytes32 indexed findingId, Ruling ruling, Severity severity);
    event DisputeResolved(bytes32 indexed findingId, Severity severity, bool rejected, uint256 locked);
    event FindingClosed(bytes32 indexed findingId, Status status);
    event ValidationPosted(bytes32 indexed findingId, uint256 indexed agentId, bytes32 requestHash);
    event ValidationSkipped(bytes32 indexed findingId, uint256 indexed agentId);
    event KeeperSet(address keeper);
    event OperatorsSet(address operators);
    event GuardianSet(address guardian);
    event DisputeResolverSet(address resolver);
    event ClaimsPausedSet(bool paused);
    event RatingWindowSet(uint64 ratingWindow);
    event ReviewWindowSet(uint64 reviewWindow);
    event SettleGraceSet(uint64 settleGrace);
    event ResolverWindowSet(uint64 resolverWindow);
    event ValidationBaseURISet(string uri);
    event BoostSet(address boost);
    event BondPosted(bytes32 indexed findingId, address indexed operator, Severity severity, uint256 amount);
    event BondReturned(bytes32 indexed findingId, address indexed operator, uint256 amount);
    event BondSlashed(bytes32 indexed findingId, address indexed operator, uint256 amount, uint256 remaining);
    event BondCreditWithdrawn(address indexed operator, uint256 amount);
    event SlashedBondsCollected(address indexed treasury, uint256 amount);
    event BondTableSet(uint128 crit, uint128 high, uint128 med, uint128 low);

    error ZeroAddress();
    error ZeroFinding();
    error ZeroRootCause();
    error NotKeeper();
    error NotGuardian();
    error NotResolver();
    error NotClient();
    error NotPot();
    error NotCheckerNet();
    error ClaimsArePaused();
    error FindingExists(bytes32 findingId);
    error NotInScope(address target, uint64 chainId);
    error BadTier(uint8 tier);
    error BadStatus(bytes32 findingId, Status status);
    error BadSplit();
    error ReviewClosed(uint64 reviewEndsAt);
    error CannotRaiseSeverity();
    error NothingToDispute();
    error NoEvidence();
    error NotEscalated(bytes32 findingId);
    error ResolverWindowClosed(uint64 resolverDeadline);
    error BadConfig();
    error NoBond(bytes32 findingId, address operator);
    error BondExists(bytes32 findingId, address operator);
    error BondNotPosted(bytes32 findingId);
    error BondNotRefunded(bytes32 findingId);
    error InsufficientBondCredit(uint256 credit, uint256 requested);
    error NotEnoughGas(uint256 floor);
    error NoRenounce();

    modifier onlyKeeper() {
        if (msg.sender != keeper) revert NotKeeper();
        _;
    }

    modifier onlyPot() {
        if (msg.sender != address(pot)) revert NotPot();
        _;
    }

    constructor(
        address scope_,
        address pot_,
        address checkerNet_,
        address validation_,
        address keeper_,
        address guardian_,
        address resolver_,
        address owner_
    ) Ownable(owner_) {
        if (
            scope_ == address(0) || pot_ == address(0) || checkerNet_ == address(0) || validation_ == address(0)
                || keeper_ == address(0) || guardian_ == address(0) || resolver_ == address(0)
        ) revert ZeroAddress();
        scope = ISapperScope(scope_);
        pot = ISapperBountyPot(pot_);
        checkerNet = ISapperCheckerNet(checkerNet_);
        validation = IERC8004Validation(validation_);
        bondToken = checkerNet.stakeToken();
        uint256 supply = bondToken.totalSupply();
        _setBondTable(
            ISapperBountyPot.Table(
                SafeCast.toUint128(supply * 5 / 10_000),
                SafeCast.toUint128(supply * 2 / 10_000),
                SafeCast.toUint128(supply * 5 / 100_000),
                0
            )
        );
        keeper = keeper_;
        guardian = guardian_;
        disputeResolver = resolver_;
        emit KeeperSet(keeper_);
        emit GuardianSet(guardian_);
        emit DisputeResolverSet(resolver_);
    }

    /// @notice Posts the caller's bond for a claim it is about to make on `findingId` at `claimed`
    /// severity, priced from the tier table in force now. Only a bond posted by the claim's
    /// Breaker operator lets the keeper claim, and the claimed severity caps what the finding pays.
    function postBond(bytes32 findingId, Severity claimed) external nonReentrant {
        if (findingId == 0) revert ZeroFinding();
        if (_findings[findingId].status != Status.None) revert FindingExists(findingId);
        Bond storage b = _bonds[findingId][msg.sender];
        if (b.status != BondStatus.None) revert BondExists(findingId, msg.sender);
        ISapperBountyPot.Table memory terms = _bondTable;
        uint256 amount = priceOf(terms, claimed);
        b.operator = msg.sender;
        b.severity = claimed;
        b.status = BondStatus.Posted;
        b.amount = uint128(amount);
        b.terms = terms;
        heldBonds += amount;
        if (amount != 0) bondToken.safeTransferFrom(msg.sender, address(this), amount);
        emit BondPosted(findingId, msg.sender, claimed, amount);
    }

    /// @notice Takes back a bond no claim has used. Credits it to the operator's withdrawable balance.
    function cancelBond(bytes32 findingId) external {
        Bond storage b = _bonds[findingId][msg.sender];
        if (b.status != BondStatus.Posted) revert BondNotPosted(findingId);
        _returnBond(findingId, b);
    }

    /// @notice Returns a held bond whose lock the pot refunded at expiry, for the rare refund that
    /// could not reach this gate. Anyone may call it.
    function releaseBond(bytes32 findingId) external {
        Bond storage b = _bonds[findingId][_findings[findingId].breakerOperator];
        if (b.status != BondStatus.Held) revert BondNotPosted(findingId);
        if (pot.lockOf(findingId).status != ISapperBountyPot.LockStatus.Refunded) revert BondNotRefunded(findingId);
        _returnBond(findingId, b);
    }

    function withdrawBondCredit(uint256 amount) external nonReentrant {
        uint256 credit = bondCredit[msg.sender];
        if (amount > credit) revert InsufficientBondCredit(credit, amount);
        bondCredit[msg.sender] = credit - amount;
        bondToken.safeTransfer(msg.sender, amount);
        emit BondCreditWithdrawn(msg.sender, amount);
    }

    /// @notice Sends every slashed bond to the pot's treasury. Anyone may call it.
    function collectSlashedBonds() external nonReentrant returns (uint256 amount) {
        amount = slashedBonds;
        slashedBonds = 0;
        address to = pot.treasury();
        bondToken.safeTransfer(to, amount);
        emit SlashedBondsCollected(to, amount);
    }

    /// @notice Requests a checker round and locks the client's price for the bonded severity, capped by
    /// its unlocked balance, until `ratingWindow` ends. An unrated claim is refundable by anyone
    /// after that, and its bond returns to the Breaker at the same moment.
    /// @param tier Size tier: 0, 1, 2 draw 3, 4, 5 checkers.
    function claim(
        bytes32 findingId,
        address target,
        uint64 chainId,
        uint64 forkBlock,
        bytes32 bundleHash,
        address breakerOperator,
        uint256 agentId,
        uint8 tier
    ) external {
        if (msg.sender != keeper && msg.sender != operators) revert NotKeeper();
        if (claimsPaused) revert ClaimsArePaused();
        if (findingId == 0) revert ZeroFinding();
        if (breakerOperator == address(0)) revert ZeroAddress();
        if (tier > MAX_TIER) revert BadTier(tier);
        Finding storage f = _findings[findingId];
        if (f.status != Status.None) revert FindingExists(findingId);
        ISapperScope.Entry memory e = scope.entry(target, chainId);
        if (!e.active) revert NotInScope(target, chainId);

        f.target = target;
        f.chainId = chainId;
        f.client = e.client;
        f.forkBlock = forkBlock;
        f.breakerOperator = breakerOperator;
        f.agentId = agentId;
        f.bundleHash = bundleHash;
        f.status = Status.Claimed;
        Severity claimed = _holdBond(findingId, breakerOperator);

        _requestRound(findingId, target, chainId, breakerOperator, e.client, tier);
        uint64 expiry = uint64(block.timestamp) + ratingWindow;
        pot.lockForFinding(findingId, e.client, expiry);
        if (claimed != Severity.Critical) pot.adjustLock(findingId, claimed, expiry);
        emit FindingClaimed(findingId, target, e.client, chainId, forkBlock, bundleHash, breakerOperator, agentId);
        // The boost follows the claim but can never stop one. A starved checkpoint would be skipped,
        // so a claim too short of gas for it reverts.
        if (boost != address(0)) {
            if (gasleft() < BOOST_GAS_FLOOR) revert NotEnoughGas(BOOST_GAS_FLOOR);
            try IBoostCheckpoint(boost).checkpoint(findingId) {} catch {}
        }
    }

    /// @dev Never reverts for a finding the pot already refunded, so the checker net can always
    /// finalize its round and release its checkers. A majority that failed the replay slashes the
    /// bond; a round with no majority decided nothing about the claim and returns it.
    function onCheckerConsensus(bytes32 findingId, bool confirmed, bytes32 resultHash) external {
        if (msg.sender != address(checkerNet)) revert NotCheckerNet();
        emit CheckerConsensus(findingId, confirmed, resultHash);
        if (_findings[findingId].status == Status.Expired) return;
        Finding storage f = _expect(findingId, Status.Claimed);
        f.resultHash = resultHash;
        if (confirmed) {
            f.status = Status.Confirmed;
            return;
        }
        f.status = Status.Rejected;
        pot.releaseLock(findingId);
        Bond storage b = _bonds[findingId][f.breakerOperator];
        if (checkerNet.consensusCheckers(findingId).length == 0) _returnBond(findingId, b);
        else _slashBond(findingId, b, 0);
    }

    function rate(
        bytes32 findingId,
        Severity severity,
        bytes32 rootCauseHash,
        address[] calldata workers,
        uint16[] calldata workerBps
    ) external onlyKeeper {
        Finding storage f = _expect(findingId, Status.Confirmed);
        if (rootCauseHash == 0) revert ZeroRootCause();
        _checkSplit(workers, workerBps);
        f.rootCauseHash = rootCauseHash;

        bytes32 key = _rootKey(f, rootCauseHash);
        bytes32 original = rootCauseFinding[key];
        Bond storage b = _bonds[findingId][f.breakerOperator];
        if (original != 0) {
            f.status = Status.Rejected;
            pot.releaseLock(findingId);
            _slashBond(findingId, b, 0);
            emit DuplicateRejected(findingId, original, rootCauseHash);
            return;
        }
        rootCauseFinding[key] = findingId;
        if (severity > b.severity) severity = b.severity;
        else _lowerBond(findingId, b, severity);

        uint64 reviewEndsAt = uint64(block.timestamp) + reviewWindow;
        f.severity = severity;
        f.workers = workers;
        f.workerBps = workerBps;
        f.reviewEndsAt = reviewEndsAt;
        f.status = Status.Review;
        uint256 locked = pot.adjustLock(findingId, severity, reviewEndsAt + settleGrace);
        emit FindingRated(findingId, severity, rootCauseHash, locked, reviewEndsAt);
    }

    /// @notice The client contests a rated finding during its review window: a lower severity, or a
    /// known issue when `duplicateOf` is set. Staked checkers who did not replay the finding, do not
    /// work on it and are not its client vote on the claim. With fewer than three eligible, the
    /// resolver decides instead.
    /// @param evidenceHash Commits to what the client submitted in support of the claim.
    function dispute(bytes32 findingId, Severity proposedSeverity, bytes32 duplicateOf, bytes32 evidenceHash) external {
        Finding storage f = _expect(findingId, Status.Review);
        if (msg.sender != f.client) revert NotClient();
        if (block.timestamp >= f.reviewEndsAt) revert ReviewClosed(f.reviewEndsAt);
        if (evidenceHash == 0) revert NoEvidence();
        Ruling kind = duplicateOf == 0 ? Ruling.Lower : Ruling.Duplicate;
        if (kind == Ruling.Lower && proposedSeverity >= f.severity) revert NothingToDispute();

        f.status = Status.Disputed;
        Dispute storage d = _disputes[findingId];
        d.proposedSeverity = proposedSeverity;
        d.duplicateOf = duplicateOf;
        d.evidenceHash = evidenceHash;
        emit FindingDisputed(findingId, proposedSeverity, duplicateOf, evidenceHash);

        address[] memory exclude = new address[](f.workers.length + 2);
        exclude[0] = f.breakerOperator;
        exclude[1] = f.client;
        for (uint256 i; i < f.workers.length; ++i) {
            exclude[i + 2] = f.workers[i];
        }
        if (checkerNet.openVote(findingId, f.severity, kind, proposedSeverity, exclude)) {
            d.stage = DisputeStage.Voting;
        } else {
            _escalate(findingId, d);
        }
    }

    /// @notice Applies a closed checker vote. A re-rate is priced against the table frozen at claim
    /// time and only lowers the lock; a duplicate releases all of it.
    /// @dev Never reverts, so the checker net can always finalize the vote and release its
    /// checkers. A lock at or past its expiry belongs to the client's refund and is left alone.
    function onDisputeVote(bytes32 findingId, bool quorum, Ruling ruling, Severity severity) external {
        if (msg.sender != address(checkerNet)) revert NotCheckerNet();
        Finding storage f = _findings[findingId];
        Dispute storage d = _disputes[findingId];
        if (f.status != Status.Disputed || d.stage != DisputeStage.Voting) return;
        if (!quorum) {
            _escalate(findingId, d);
            return;
        }
        ISapperBountyPot.Lock memory l = pot.lockOf(findingId);
        if (block.timestamp >= l.expiry) return;
        d.stage = DisputeStage.Voted;
        emit DisputeVoted(findingId, ruling, severity);
        _close(findingId, f, ruling == Ruling.Duplicate, ruling == Ruling.Keep ? f.severity : severity, l);
    }

    /// @notice Fallback for a dispute the checkers could not decide. Open only after the vote found
    /// no quorum, until `resolverDeadline`; after that the lock runs to its expiry and returns to
    /// the client. A re-rate can only lower severity, priced as a vote's would be.
    function resolve(bytes32 findingId, Severity finalSeverity, bool reject) external {
        if (msg.sender != disputeResolver) revert NotResolver();
        Finding storage f = _expect(findingId, Status.Disputed);
        Dispute storage d = _disputes[findingId];
        if (d.stage != DisputeStage.Fallback) revert NotEscalated(findingId);
        if (block.timestamp > d.resolverDeadline) revert ResolverWindowClosed(d.resolverDeadline);
        if (!reject && finalSeverity > f.severity) revert CannotRaiseSeverity();
        d.stage = DisputeStage.Resolved;
        _close(findingId, f, reject, finalSeverity, pot.lockOf(findingId));
    }

    function onSettled(bytes32 findingId) external onlyPot {
        Finding storage f = _expect(findingId, Status.Review);
        f.status = Status.Settled;
        _returnBond(findingId, _bonds[findingId][f.breakerOperator]);
        emit FindingClosed(findingId, Status.Settled);
        if (f.agentId != 0) _postValidation(findingId, f);
    }

    function onExpired(bytes32 findingId) external onlyPot {
        Finding storage f = _findings[findingId];
        Status s = f.status;
        if (s != Status.Claimed && s != Status.Confirmed && s != Status.Review && s != Status.Disputed) return;
        f.status = Status.Expired;
        _returnBond(findingId, _bonds[findingId][f.breakerOperator]);
        emit FindingClosed(findingId, Status.Expired);
    }

    /// @dev Ownership moves only to an owner that accepts it, so there is always one.
    function renounceOwnership() public view override onlyOwner {
        revert NoRenounce();
    }

    function setClaimsPaused(bool paused) external {
        if (msg.sender != guardian && msg.sender != owner()) revert NotGuardian();
        claimsPaused = paused;
        emit ClaimsPausedSet(paused);
    }

    function setKeeper(address keeper_) external onlyOwner {
        if (keeper_ == address(0)) revert ZeroAddress();
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    function setOperators(address operators_) external onlyOwner {
        operators = operators_;
        emit OperatorsSet(operators_);
    }

    function setGuardian(address guardian_) external onlyOwner {
        if (guardian_ == address(0)) revert ZeroAddress();
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function setDisputeResolver(address resolver_) external onlyOwner {
        if (resolver_ == address(0)) revert ZeroAddress();
        disputeResolver = resolver_;
        emit DisputeResolverSet(resolver_);
    }

    function setRatingWindow(uint64 window) external onlyOwner {
        if (window == 0 || window > MAX_RATING_WINDOW) revert BadConfig();
        ratingWindow = window;
        emit RatingWindowSet(window);
    }

    function setReviewWindow(uint64 window) external onlyOwner {
        if (window == 0 || window > MAX_REVIEW_WINDOW) revert BadConfig();
        reviewWindow = window;
        emit ReviewWindowSet(window);
    }

    function setSettleGrace(uint64 grace) external onlyOwner {
        if (grace == 0 || grace > MAX_SETTLE_GRACE) revert BadConfig();
        settleGrace = grace;
        emit SettleGraceSet(grace);
    }

    function setResolverWindow(uint64 window) external onlyOwner {
        if (window == 0 || window > MAX_RESOLVER_WINDOW) revert BadConfig();
        resolverWindow = window;
        emit ResolverWindowSet(window);
    }

    /// @notice Tier bonds for claims posted from now on. Each tier's bond is at most the next one up.
    function setBondTable(ISapperBountyPot.Table calldata t) external onlyOwner {
        _setBondTable(t);
    }

    function setBoost(address boost_) external onlyOwner {
        boost = boost_;
        emit BoostSet(boost_);
    }

    function setValidationBaseURI(string calldata uri) external onlyOwner {
        validationBaseURI = uri;
        emit ValidationBaseURISet(uri);
    }

    function settleable(bytes32 findingId) external view returns (bool) {
        Finding storage f = _findings[findingId];
        return f.status == Status.Review && block.timestamp >= f.reviewEndsAt;
    }

    function payees(bytes32 findingId)
        external
        view
        returns (address[] memory workers, uint16[] memory workerBps, address[] memory checkers)
    {
        Finding storage f = _findings[findingId];
        return (f.workers, f.workerBps, checkerNet.consensusCheckers(findingId));
    }

    function status(bytes32 findingId) external view returns (Status) {
        return _findings[findingId].status;
    }

    function finding(bytes32 findingId) external view returns (Finding memory) {
        return _findings[findingId];
    }

    function disputeOf(bytes32 findingId) external view returns (Dispute memory) {
        return _disputes[findingId];
    }

    function bondOf(bytes32 findingId, address operator) external view returns (Bond memory) {
        return _bonds[findingId][operator];
    }

    function bondTable() external view returns (ISapperBountyPot.Table memory) {
        return _bondTable;
    }

    function bondFor(Severity severity) external view returns (uint256) {
        return priceOf(_bondTable, severity);
    }

    /// @dev Needs this gate to be an operator of `agentId` on the identity registry. A refusal
    /// there is recorded as skipped so it can never block a payout. The hash commits to the
    /// settle block so nobody can occupy it in the registry ahead of time.
    function _postValidation(bytes32 findingId, Finding storage f) private {
        bytes32 requestHash = keccak256(abi.encode(block.chainid, address(this), findingId, f.resultHash, block.number));
        string memory uri = bytes(validationBaseURI).length == 0
            ? ""
            : string.concat(validationBaseURI, Strings.toHexString(uint256(findingId), 32));
        // A request starved of gas would be skipped for good, so a short call reverts and its
        // caller, or a gas estimate, has to supply what the post needs.
        if (gasleft() < VALIDATION_GAS_FLOOR) revert NotEnoughGas(VALIDATION_GAS_FLOOR);
        try validation.validationRequest(address(this), f.agentId, uri, requestHash) {}
        catch {
            emit ValidationSkipped(findingId, f.agentId);
            return;
        }
        validation.validationResponse(requestHash, CONFIRMED_RESPONSE, uri, f.resultHash, _tag(f.severity));
        validationRequestOf[findingId] = requestHash;
        emit ValidationPosted(findingId, f.agentId, requestHash);
    }

    /// @dev Neither the Breaker nor the target's client checks the finding. A target is closed to
    /// outside operators unless its client opened it at the registry, and a closed target's round
    /// draws Sapper-run checkers only.
    function _requestRound(
        bytes32 findingId,
        address target,
        uint64 chainId,
        address breakerOperator,
        address client,
        uint8 tier
    ) private {
        address[] memory exclude = new address[](2);
        exclude[0] = breakerOperator;
        exclude[1] = client;
        address registry = operators;
        bool closed = registry == address(0) || !ISapperOperators(registry).isOpen(target, chainId);
        checkerNet.openRound(findingId, BASE_CHECKERS + tier, exclude, closed);
    }

    function _holdBond(bytes32 findingId, address operator) private returns (Severity) {
        Bond storage b = _bonds[findingId][operator];
        if (b.status != BondStatus.Posted) revert NoBond(findingId, operator);
        b.status = BondStatus.Held;
        return b.severity;
    }

    /// @dev Keeps the lowered tier's bond, capped by what is held, and slashes the rest.
    function _lowerBond(bytes32 findingId, Bond storage b, Severity severity) private {
        if (b.status != BondStatus.Held) return;
        b.severity = severity;
        _slashBond(findingId, b, priceOf(b.terms, severity));
    }

    function _slashBond(bytes32 findingId, Bond storage b, uint256 keep) private {
        if (b.status != BondStatus.Held) return;
        if (keep == 0) b.status = BondStatus.Closed;
        if (keep >= b.amount) return;
        uint256 cut = b.amount - keep;
        b.amount = uint128(keep);
        heldBonds -= cut;
        slashedBonds += cut;
        emit BondSlashed(findingId, b.operator, cut, keep);
    }

    function _returnBond(bytes32 findingId, Bond storage b) private {
        if (b.status != BondStatus.Held && b.status != BondStatus.Posted) return;
        uint256 amount = b.amount;
        b.amount = 0;
        b.status = BondStatus.Closed;
        heldBonds -= amount;
        bondCredit[b.operator] += amount;
        emit BondReturned(findingId, b.operator, amount);
    }

    function _setBondTable(ISapperBountyPot.Table memory t) private {
        if (t.high > t.crit || t.med > t.high || t.low > t.med) revert BadConfig();
        _bondTable = t;
        emit BondTableSet(t.crit, t.high, t.med, t.low);
    }

    function _escalate(bytes32 findingId, Dispute storage d) private {
        d.stage = DisputeStage.Fallback;
        d.resolverDeadline = uint64(block.timestamp) + resolverWindow;
        emit DisputeEscalated(findingId, d.resolverDeadline);
    }

    function _close(
        bytes32 findingId,
        Finding storage f,
        bool reject,
        Severity finalSeverity,
        ISapperBountyPot.Lock memory l
    ) private {
        Bond storage b = _bonds[findingId][f.breakerOperator];
        if (reject) {
            f.status = Status.Rejected;
            delete rootCauseFinding[_rootKey(f, f.rootCauseHash)];
            pot.releaseLock(findingId);
            _slashBond(findingId, b, 0);
            emit DisputeResolved(findingId, f.severity, true, 0);
            return;
        }
        uint256 amount = l.amount;
        if (finalSeverity < f.severity) {
            amount = pot.adjustLock(findingId, finalSeverity, l.expiry);
            f.severity = finalSeverity;
            _lowerBond(findingId, b, finalSeverity);
        }
        f.status = Status.Review;
        f.reviewEndsAt = uint64(block.timestamp);
        emit DisputeResolved(findingId, finalSeverity, false, amount);
    }

    function _expect(bytes32 findingId, Status s) private view returns (Finding storage f) {
        f = _findings[findingId];
        if (f.status != s) revert BadStatus(findingId, f.status);
    }

    function _checkSplit(address[] calldata workers, uint16[] calldata workerBps) private pure {
        uint256 n = workers.length;
        if (n == 0 || n > MAX_WORKERS || n != workerBps.length) revert BadSplit();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            if (workers[i] == address(0)) revert BadSplit();
            sum += workerBps[i];
        }
        if (sum != BPS) revert BadSplit();
    }

    function _rootKey(Finding storage f, bytes32 rootCauseHash) private view returns (bytes32) {
        return keccak256(abi.encode(f.client, f.target, f.chainId, rootCauseHash));
    }

    function _tag(Severity s) private pure returns (string memory) {
        if (s == Severity.Critical) return "critical";
        if (s == Severity.High) return "high";
        if (s == Severity.Medium) return "medium";
        return "low";
    }
}
