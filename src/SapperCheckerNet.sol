// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ISapperCheckerNet, Ruling} from "./interfaces/ISapperCheckerNet.sol";
import {ISapperSettlementGate} from "./interfaces/ISapperSettlementGate.sol";
import {Severity} from "./interfaces/ISapperBountyPot.sol";

/// @notice Staked checkers replay a finding and vote by commit/reveal. A strict majority of the
/// assigned checkers on the same (passed, resultHash) decides; everyone else assigned is slashed.
/// A disputed finding goes to a second commit/reveal vote among checkers who did not replay it,
/// weighted by stake. Both draws pick checkers in proportion to the same weight: free stake,
/// capped at `WEIGHT_CAP` times the minimum stake.
/// @dev A draw is requested in one block and made in a later one, seeded by the hash of the block
/// that held the request. Whoever makes the request cannot know that hash, so neither the finding
/// id nor the timing of the request chooses the checkers. A round the gate marks restricted draws
/// only checkers the owner has flagged as Sapper-run.
contract SapperCheckerNet is ISapperCheckerNet, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant SLASH_BPS = 1_000;
    uint8 public constant MAX_STRIKES = 3;
    uint8 public constant MIN_ROUND = 3;
    uint8 public constant MAX_ROUND = 5;
    uint8 public constant VOTE_SIZE = 5;
    uint256 public constant WEIGHT_CAP = 3;
    uint64 public constant MAX_COOLDOWN = 30 days;
    uint64 public constant MAX_WINDOW = 1 days;

    struct Checker {
        uint256 stake;
        uint256 pending;
        uint64 unlockAt;
        uint32 openRounds;
        uint8 strikes;
        bool removed;
    }

    struct Vote {
        bool assigned;
        bool revealed;
        bool passed;
        bytes32 commitment;
        bytes32 resultHash;
    }

    struct Round {
        uint64 commitEnd;
        uint64 revealEnd;
        uint8 committed;
        uint8 revealed;
        bool finalized;
        bool confirmed;
        bytes32 resultHash;
        address[] assigned;
        address[] consensus;
    }

    /// @dev `weight` is the checker's capped free stake when the vote was drawn.
    struct Ballot {
        bool assigned;
        bool revealed;
        Ruling ruling;
        Severity severity;
        uint8 option;
        uint128 weight;
        bytes32 commitment;
    }

    /// @dev Outcomes are ranked by what the finding pays: option 0 is a duplicate, option 1 + s is
    /// severity s, and `rated` + 1 keeps the rating. A ballot counts at most for the client's claim,
    /// so every counted option is at or above `claim` and lower options sit nearer the claim.
    /// `support` is the weight behind `outcome`; `revealedWeight` the weight of every reveal.
    struct VoteRound {
        uint64 commitEnd;
        uint64 revealEnd;
        uint8 committed;
        uint8 revealed;
        bool finalized;
        bool quorum;
        Severity rated;
        uint8 claim;
        uint8 outcome;
        uint128 revealedWeight;
        uint128 support;
        address[] assigned;
    }

    /// @dev A draw waiting for its seed block. `seedBlock` is zero when nothing is pending.
    struct Pending {
        uint64 seedBlock;
        uint8 size;
        address[] exclude;
    }

    /// @dev Arbitrum's system precompile. On an Orbit chain `block.number` and `blockhash` follow
    /// the parent chain, so the chain's own block number and hashes are read here.
    address private constant ARB_SYS = address(100);
    /// @dev Gas given to an ArbSys call. Where the precompile is absent or only a stub, a failed
    /// call burns what it was given, so it is given little.
    uint256 private constant ARB_SYS_GAS = 100_000;

    IERC20 public immutable stakeToken;
    ISapperSettlementGate public gate;
    address public treasury;
    uint256 public minStake;
    uint64 public cooldown = 7 days;
    uint64 public commitWindow = 5 minutes;
    uint64 public revealWindow = 30 minutes;

    address[] private _pool;
    mapping(address => uint256) private _poolSlot;
    mapping(address => Checker) private _checkers;
    mapping(bytes32 => Round) private _rounds;
    mapping(bytes32 => mapping(address => Vote)) private _votes;
    mapping(bytes32 => VoteRound) private _voteRounds;
    mapping(bytes32 => mapping(address => Ballot)) private _ballots;
    mapping(bytes32 => Pending) private _pendingRounds;
    mapping(bytes32 => Pending) private _pendingVotes;

    /// @dev Checkers Sapper runs itself. Only they are drawn for a restricted finding.
    mapping(address => bool) public sapperRun;
    /// @dev Findings whose replay round and dispute vote draw Sapper-run checkers only.
    mapping(bytes32 => bool) public restricted;

    event Staked(address indexed checker, uint256 amount, uint256 total);
    event UnstakeRequested(address indexed checker, uint256 amount, uint64 unlockAt);
    event StakeWithdrawn(address indexed checker, uint256 amount);
    event RoundRequested(bytes32 indexed findingId, uint64 seedBlock, bool restricted);
    event RoundOpened(bytes32 indexed findingId, address[] checkers, uint64 commitEnd, uint64 revealEnd);
    event Committed(bytes32 indexed findingId, address indexed checker, bytes32 commitment);
    event Revealed(bytes32 indexed findingId, address indexed checker, bool passed, bytes32 resultHash);
    event RoundFinalized(bytes32 indexed findingId, bool confirmed, bytes32 resultHash, address[] consensus);
    event VoteOpened(
        bytes32 indexed findingId,
        address[] checkers,
        uint64 commitEnd,
        uint64 revealEnd,
        Severity rated,
        Ruling claim,
        Severity claimed
    );
    event VoteRequested(bytes32 indexed findingId, uint64 seedBlock);
    event SapperRunSet(address indexed checker, bool sapperRun);
    event VoteCommitted(bytes32 indexed findingId, address indexed checker, bytes32 commitment);
    event VoteRevealed(bytes32 indexed findingId, address indexed checker, Ruling ruling, Severity severity);
    event VoteFinalized(
        bytes32 indexed findingId, bool quorum, Ruling ruling, Severity severity, uint8 revealed, uint128 support
    );
    event Slashed(address indexed checker, bytes32 indexed findingId, uint256 amount, uint8 strikes);
    event CheckerRemoved(address indexed checker);
    event GateSet(address gate);
    event TreasurySet(address treasury);
    event MinStakeSet(uint256 minStake);
    event CooldownSet(uint64 cooldown);
    event WindowsSet(uint64 commitWindow, uint64 revealWindow);

    error ZeroAddress();
    error ZeroAmount();
    error NotGate();
    error GateAlreadySet();
    error Removed();
    error ExceedsFreeStake(uint256 free, uint256 requested);
    error BelowMinStake(uint256 free, uint256 minStake);
    error NothingPending();
    error CooldownActive(uint64 unlockAt);
    error AssignedToOpenRound(uint32 openRounds);
    error BadRoundSize(uint8 n);
    error RoundExists(bytes32 findingId);
    error NoRound(bytes32 findingId);
    error NotEnoughCheckers(uint256 eligible, uint256 needed);
    error NotAssigned();
    error CommitClosed();
    error AlreadyCommitted();
    error EmptyCommitment();
    error NotCommitted();
    error AlreadyRevealed();
    error RevealNotOpen();
    error RevealClosed();
    error CommitmentMismatch();
    error RoundStillOpen();
    error AlreadyFinalized();
    error VoteExists(bytes32 findingId);
    error NoVote(bytes32 findingId);
    error VoteStillOpen();
    error NothingToDraw(bytes32 findingId);
    error DrawNotReady(uint64 seedBlock);
    error BadConfig();
    error NoRenounce();

    modifier onlyGate() {
        if (msg.sender != address(gate)) revert NotGate();
        _;
    }

    constructor(address stakeToken_, address treasury_, uint256 minStake_, address owner_) Ownable(owner_) {
        if (stakeToken_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (minStake_ == 0) revert BadConfig();
        stakeToken = IERC20(stakeToken_);
        treasury = treasury_;
        minStake = minStake_;
        emit TreasurySet(treasury_);
        emit MinStakeSet(minStake_);
    }

    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Checker storage c = _checkers[msg.sender];
        if (c.removed) revert Removed();
        bool joining = _poolSlot[msg.sender] == 0;
        // Every draw walks the whole pool, so an account joins it only with the minimum free stake.
        if (joining && c.stake + amount - c.pending < minStake) {
            revert BelowMinStake(c.stake + amount - c.pending, minStake);
        }
        stakeToken.safeTransferFrom(msg.sender, address(this), amount);
        c.stake += amount;
        if (joining) {
            _pool.push(msg.sender);
            _poolSlot[msg.sender] = _pool.length;
        }
        emit Staked(msg.sender, amount, c.stake);
    }

    function requestUnstake(uint256 amount) external {
        if (amount == 0) revert ZeroAmount();
        Checker storage c = _checkers[msg.sender];
        uint256 free = c.stake - c.pending;
        if (amount > free) revert ExceedsFreeStake(free, amount);
        c.pending += amount;
        c.unlockAt = uint64(block.timestamp) + cooldown;
        emit UnstakeRequested(msg.sender, amount, c.unlockAt);
    }

    function withdrawStake() external nonReentrant {
        Checker storage c = _checkers[msg.sender];
        uint256 amount = c.pending;
        if (amount == 0) revert NothingPending();
        if (block.timestamp < c.unlockAt) revert CooldownActive(c.unlockAt);
        if (c.openRounds != 0) revert AssignedToOpenRound(c.openRounds);
        c.pending = 0;
        c.unlockAt = 0;
        c.stake -= amount;
        // Stake left below the minimum leaves the pool with it, so every entry stands for the minimum.
        if (c.stake < minStake) _leave(msg.sender);
        stakeToken.safeTransfer(msg.sender, amount);
        emit StakeWithdrawn(msg.sender, amount);
    }

    /// @notice Requests the replay round for a finding. The checkers are drawn by `draw` in a later
    /// block. Reverts when fewer than `n` checkers could be drawn now.
    /// @param restrict Draw Sapper-run checkers only, for this round and for a later dispute vote.
    function openRound(bytes32 findingId, uint8 n, address[] calldata exclude, bool restrict) external onlyGate {
        if (n < MIN_ROUND || n > MAX_ROUND) revert BadRoundSize(n);
        Round storage r = _rounds[findingId];
        Pending storage p = _pendingRounds[findingId];
        if (r.assigned.length != 0 || r.finalized || p.seedBlock != 0) revert RoundExists(findingId);
        (,, uint256 eligible) = _weights(exclude, r.assigned, restrict);
        if (eligible < n) revert NotEnoughCheckers(eligible, n);

        restricted[findingId] = restrict;
        p.size = n;
        p.exclude = exclude;
        (, p.seedBlock) = _chainBlock();
        emit RoundRequested(findingId, p.seedBlock, restrict);
    }

    /// @notice Draws a requested replay round in proportion to capped free stake, seeded by the
    /// hash of the block that held the request. Anyone may call it from the next block on.
    /// @dev A seed block whose hash has aged out is replaced by the current block and the draw
    /// waits again. If the pool shrank below the round size since the request, the round ends
    /// without a majority, which releases the finding's lock and returns its bond.
    function draw(bytes32 findingId) external nonReentrant {
        Pending storage p = _pendingRounds[findingId];
        if (p.seedBlock == 0) revert NothingToDraw(findingId);
        bytes32 blockHash = _seed(p);
        if (blockHash == 0) {
            emit RoundRequested(findingId, p.seedBlock, restricted[findingId]);
            return;
        }
        Round storage r = _rounds[findingId];
        uint8 n = p.size;
        (address[] memory drawn, uint256 picked) =
            _draw(keccak256(abi.encode(findingId, blockHash)), n, p.exclude, r.assigned, restricted[findingId]);
        delete _pendingRounds[findingId];
        if (picked < n) {
            r.finalized = true;
            emit RoundFinalized(findingId, false, 0, r.consensus);
            gate.onCheckerConsensus(findingId, false, 0);
            return;
        }

        for (uint256 i; i < n; ++i) {
            r.assigned.push(drawn[i]);
            _votes[findingId][drawn[i]].assigned = true;
            ++_checkers[drawn[i]].openRounds;
        }
        r.commitEnd = uint64(block.timestamp) + commitWindow;
        r.revealEnd = r.commitEnd + revealWindow;
        emit RoundOpened(findingId, drawn, r.commitEnd, r.revealEnd);
    }

    /// @notice Requests the dispute vote on a rated finding, among checkers that were neither
    /// assigned to its replay round nor listed in `exclude`. Returns false and requests nothing
    /// when fewer than three are eligible now.
    /// @param claim What the client claims: `Lower` to `claimed`, or `Duplicate`.
    function openVote(bytes32 findingId, Severity rated, Ruling claim, Severity claimed, address[] calldata exclude)
        external
        onlyGate
        returns (bool requested)
    {
        VoteRound storage v = _voteRounds[findingId];
        Pending storage p = _pendingVotes[findingId];
        if (v.assigned.length != 0 || v.finalized || p.seedBlock != 0) revert VoteExists(findingId);
        (,, uint256 eligible) = _weights(exclude, _rounds[findingId].assigned, restricted[findingId]);
        if (eligible < MIN_ROUND) return false;

        v.rated = rated;
        v.claim = _option(claim, claimed, rated);
        p.size = VOTE_SIZE;
        p.exclude = exclude;
        (, p.seedBlock) = _chainBlock();
        emit VoteRequested(findingId, p.seedBlock);
        return true;
    }

    /// @notice Draws a requested dispute vote: five checkers, or three when fewer than five are
    /// eligible. With fewer than three left, the vote closes without quorum and the gate hands the
    /// dispute to its resolver.
    function drawVote(bytes32 findingId) external nonReentrant {
        Pending storage p = _pendingVotes[findingId];
        if (p.seedBlock == 0) revert NothingToDraw(findingId);
        bytes32 blockHash = _seed(p);
        if (blockHash == 0) {
            emit VoteRequested(findingId, p.seedBlock);
            return;
        }
        VoteRound storage v = _voteRounds[findingId];
        (address[] memory pool, uint256 picked) = _draw(
            keccak256(abi.encode(findingId, "vote", blockHash)),
            VOTE_SIZE,
            p.exclude,
            _rounds[findingId].assigned,
            restricted[findingId]
        );
        delete _pendingVotes[findingId];
        if (picked < MIN_ROUND) {
            v.finalized = true;
            emit VoteFinalized(findingId, false, Ruling.Keep, v.rated, 0, 0);
            gate.onDisputeVote(findingId, false, Ruling.Keep, v.rated);
            return;
        }

        address[] memory drawn = new address[](picked < VOTE_SIZE ? MIN_ROUND : VOTE_SIZE);
        for (uint256 i; i < drawn.length; ++i) {
            drawn[i] = pool[i];
            Checker storage c = _checkers[drawn[i]];
            Ballot storage b = _ballots[findingId][drawn[i]];
            v.assigned.push(drawn[i]);
            b.assigned = true;
            b.weight = uint128(_weight(c));
            ++c.openRounds;
        }
        v.commitEnd = uint64(block.timestamp) + commitWindow;
        v.revealEnd = v.commitEnd + revealWindow;
        (Ruling claim, Severity claimed) = _ruling(v.claim, v.rated);
        emit VoteOpened(findingId, drawn, v.commitEnd, v.revealEnd, v.rated, claim, claimed);
    }

    function commit(bytes32 findingId, bytes32 commitment) external {
        Round storage r = _rounds[findingId];
        Vote storage v = _votes[findingId][msg.sender];
        if (!v.assigned) revert NotAssigned();
        if (block.timestamp > r.commitEnd) revert CommitClosed();
        if (v.commitment != 0) revert AlreadyCommitted();
        if (commitment == 0) revert EmptyCommitment();
        v.commitment = commitment;
        ++r.committed;
        emit Committed(findingId, msg.sender, commitment);
    }

    /// @dev Reveals open when the commit window closes, or as soon as every assigned checker has committed.
    function reveal(bytes32 findingId, bool passed, bytes32 resultHash, bytes32 salt) external {
        Round storage r = _rounds[findingId];
        Vote storage v = _votes[findingId][msg.sender];
        if (v.commitment == 0) revert NotCommitted();
        if (v.revealed) revert AlreadyRevealed();
        if (block.timestamp <= r.commitEnd && r.committed < r.assigned.length) revert RevealNotOpen();
        if (block.timestamp > r.revealEnd) revert RevealClosed();
        if (commitmentOf(findingId, msg.sender, passed, resultHash, salt) != v.commitment) revert CommitmentMismatch();
        v.revealed = true;
        v.passed = passed;
        v.resultHash = resultHash;
        ++r.revealed;
        emit Revealed(findingId, msg.sender, passed, resultHash);
    }

    function finalize(bytes32 findingId) external nonReentrant {
        Round storage r = _rounds[findingId];
        uint256 n = r.assigned.length;
        if (n == 0) revert NoRound(findingId);
        if (r.finalized) revert AlreadyFinalized();
        if (block.timestamp <= r.revealEnd && r.revealed < n) revert RoundStillOpen();
        r.finalized = true;

        (bool found, bool passed, bytes32 resultHash) = _majority(findingId, r.assigned);
        bool confirmed = found && passed;
        r.confirmed = confirmed;
        r.resultHash = resultHash;

        uint256 slashed;
        for (uint256 i; i < n; ++i) {
            address a = r.assigned[i];
            Checker storage c = _checkers[a];
            --c.openRounds;
            Vote storage v = _votes[findingId][a];
            if (found && v.revealed && v.passed == passed && v.resultHash == resultHash) {
                r.consensus.push(a);
            } else if (found || !v.revealed) {
                slashed += _slash(a, c, findingId);
            }
        }
        if (slashed != 0) stakeToken.safeTransfer(treasury, slashed);

        emit RoundFinalized(findingId, confirmed, resultHash, r.consensus);
        gate.onCheckerConsensus(findingId, confirmed, resultHash);
    }

    function commitVote(bytes32 findingId, bytes32 commitment) external {
        VoteRound storage v = _voteRounds[findingId];
        Ballot storage b = _ballots[findingId][msg.sender];
        if (!b.assigned) revert NotAssigned();
        if (block.timestamp > v.commitEnd) revert CommitClosed();
        if (b.commitment != 0) revert AlreadyCommitted();
        if (commitment == 0) revert EmptyCommitment();
        b.commitment = commitment;
        ++v.committed;
        emit VoteCommitted(findingId, msg.sender, commitment);
    }

    /// @dev Same windows as a replay round. `severity` is read only for `Lower`; a ballot beyond the
    /// client's claim counts as the claim, and lowering to the rated severity or above counts as keep.
    function revealVote(bytes32 findingId, Ruling ruling, Severity severity, bytes32 salt) external {
        VoteRound storage v = _voteRounds[findingId];
        Ballot storage b = _ballots[findingId][msg.sender];
        if (b.commitment == 0) revert NotCommitted();
        if (b.revealed) revert AlreadyRevealed();
        if (block.timestamp <= v.commitEnd && v.committed < v.assigned.length) revert RevealNotOpen();
        if (block.timestamp > v.revealEnd) revert RevealClosed();
        if (voteCommitmentOf(findingId, msg.sender, ruling, severity, salt) != b.commitment) {
            revert CommitmentMismatch();
        }
        uint8 option = _option(ruling, severity, v.rated);
        b.revealed = true;
        b.ruling = ruling;
        b.severity = severity;
        b.option = option < v.claim ? v.claim : option;
        ++v.revealed;
        v.revealedWeight += b.weight;
        emit VoteRevealed(findingId, msg.sender, ruling, severity);
    }

    /// @notice Closes a dispute vote. Fewer than three reveals is no quorum: the gate hands the
    /// dispute to its resolver and only non-revealers are slashed. Otherwise the weighted median
    /// ballot wins, and an exact split of the weight takes the lower side, the one nearer the
    /// client's claim. When the winning ballot holds more than half the revealed weight, everyone
    /// who voted otherwise is slashed.
    function finalizeVote(bytes32 findingId) external nonReentrant {
        VoteRound storage v = _voteRounds[findingId];
        uint256 n = v.assigned.length;
        if (n == 0) revert NoVote(findingId);
        if (v.finalized) revert AlreadyFinalized();
        if (block.timestamp <= v.revealEnd && v.revealed < n) revert VoteStillOpen();
        v.finalized = true;
        v.quorum = v.revealed >= MIN_ROUND;
        if (v.quorum) (v.outcome, v.support) = _median(findingId, v);
        bool majority = v.quorum && uint256(v.support) * 2 > v.revealedWeight;

        uint256 slashed;
        for (uint256 i; i < n; ++i) {
            address a = v.assigned[i];
            Checker storage c = _checkers[a];
            --c.openRounds;
            Ballot storage b = _ballots[findingId][a];
            if (!b.revealed || (majority && b.option != v.outcome)) slashed += _slash(a, c, findingId);
        }
        if (slashed != 0) stakeToken.safeTransfer(treasury, slashed);

        (Ruling ruling, Severity severity) = v.quorum ? _ruling(v.outcome, v.rated) : (Ruling.Keep, v.rated);
        emit VoteFinalized(findingId, v.quorum, ruling, severity, v.revealed, v.support);
        gate.onDisputeVote(findingId, v.quorum, ruling, severity);
    }

    /// @dev Ownership moves only to an owner that accepts it, so there is always one.
    function renounceOwnership() public view override onlyOwner {
        revert NoRenounce();
    }

    function setGate(address gate_) external onlyOwner {
        if (gate_ == address(0)) revert ZeroAddress();
        if (address(gate) != address(0)) revert GateAlreadySet();
        gate = ISapperSettlementGate(gate_);
        emit GateSet(gate_);
    }

    /// @notice Flags a checker as run by Sapper, or clears the flag. Restricted findings draw only
    /// flagged checkers.
    function setSapperRun(address checker, bool value) external onlyOwner {
        sapperRun[checker] = value;
        emit SapperRunSet(checker, value);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function setMinStake(uint256 minStake_) external onlyOwner {
        if (minStake_ == 0) revert BadConfig();
        minStake = minStake_;
        emit MinStakeSet(minStake_);
    }

    function setCooldown(uint64 cooldown_) external onlyOwner {
        if (cooldown_ > MAX_COOLDOWN) revert BadConfig();
        cooldown = cooldown_;
        emit CooldownSet(cooldown_);
    }

    function setWindows(uint64 commitWindow_, uint64 revealWindow_) external onlyOwner {
        if (commitWindow_ == 0 || revealWindow_ == 0 || commitWindow_ > MAX_WINDOW || revealWindow_ > MAX_WINDOW) {
            revert BadConfig();
        }
        commitWindow = commitWindow_;
        revealWindow = revealWindow_;
        emit WindowsSet(commitWindow_, revealWindow_);
    }

    function consensusCheckers(bytes32 findingId) external view returns (address[] memory) {
        return _rounds[findingId].consensus;
    }

    function round(bytes32 findingId) external view returns (Round memory) {
        return _rounds[findingId];
    }

    function voteOf(bytes32 findingId, address checker) external view returns (Vote memory) {
        return _votes[findingId][checker];
    }

    function voteRound(bytes32 findingId) external view returns (VoteRound memory) {
        return _voteRounds[findingId];
    }

    function ballotOf(bytes32 findingId, address checker) external view returns (Ballot memory) {
        return _ballots[findingId][checker];
    }

    /// @dev `ruling` and `severity` hold once `finalized` with `quorum`; keep reports the rated severity.
    function voteResult(bytes32 findingId)
        external
        view
        returns (bool finalized, bool quorum, Ruling ruling, Severity severity, uint8 revealed, uint128 support)
    {
        VoteRound storage v = _voteRounds[findingId];
        (ruling, severity) = v.quorum ? _ruling(v.outcome, v.rated) : (Ruling.Keep, v.rated);
        return (v.finalized, v.quorum, ruling, severity, v.revealed, v.support);
    }

    function pendingRound(bytes32 findingId) external view returns (Pending memory) {
        return _pendingRounds[findingId];
    }

    function pendingVote(bytes32 findingId) external view returns (Pending memory) {
        return _pendingVotes[findingId];
    }

    function checkerOf(address account) external view returns (Checker memory) {
        return _checkers[account];
    }

    function isEligible(address account) external view returns (bool) {
        return _poolSlot[account] != 0 && _eligible(_checkers[account]);
    }

    /// @notice Draw and dispute-vote weight: free stake capped at `WEIGHT_CAP` times the minimum.
    function weightOf(address account) external view returns (uint256) {
        return _poolSlot[account] == 0 ? 0 : _weight(_checkers[account]);
    }

    function poolSize() external view returns (uint256) {
        return _pool.length;
    }

    function commitmentOf(bytes32 findingId, address checker, bool passed, bytes32 resultHash, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(findingId, checker, passed, resultHash, salt));
    }

    function voteCommitmentOf(bytes32 findingId, address checker, Ruling ruling, Severity severity, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(findingId, checker, ruling, severity, salt));
    }

    function _majority(bytes32 findingId, address[] storage assigned)
        private
        view
        returns (bool found, bool passed, bytes32 resultHash)
    {
        uint256 n = assigned.length;
        for (uint256 i; i < n; ++i) {
            Vote storage a = _votes[findingId][assigned[i]];
            if (!a.revealed) continue;
            uint256 count;
            for (uint256 j; j < n; ++j) {
                Vote storage b = _votes[findingId][assigned[j]];
                if (b.revealed && b.passed == a.passed && b.resultHash == a.resultHash) ++count;
            }
            if (count * 2 > n) return (true, a.passed, a.resultHash);
        }
    }

    function _median(bytes32 findingId, VoteRound storage v) private view returns (uint8 outcome, uint128 support) {
        uint128[5] memory weights;
        for (uint256 i; i < v.assigned.length; ++i) {
            Ballot storage b = _ballots[findingId][v.assigned[i]];
            if (b.revealed) weights[b.option] += b.weight;
        }
        uint256 seen;
        for (uint8 o; o < 5; ++o) {
            seen += weights[o];
            if (seen * 2 >= v.revealedWeight) return (o, weights[o]);
        }
    }

    function _option(Ruling ruling, Severity severity, Severity rated) private pure returns (uint8) {
        if (ruling == Ruling.Duplicate) return 0;
        if (ruling == Ruling.Keep || severity >= rated) return uint8(rated) + 1;
        return uint8(severity) + 1;
    }

    function _ruling(uint8 option, Severity rated) private pure returns (Ruling, Severity) {
        if (option == 0) return (Ruling.Duplicate, rated);
        if (option > uint8(rated)) return (Ruling.Keep, rated);
        return (Ruling.Lower, Severity(option - 1));
    }

    /// @dev Weighted sampling without replacement over the eligible, unexcluded pool.
    function _draw(bytes32 seed, uint8 n, address[] memory exclude, address[] storage assigned, bool restrict)
        private
        view
        returns (address[] memory drawn, uint256 picked)
    {
        (address[] memory pool, uint256[] memory weights,) = _weights(exclude, assigned, restrict);
        uint256 total;
        for (uint256 i; i < weights.length; ++i) {
            total += weights[i];
        }
        drawn = new address[](n);
        for (; picked < n && total != 0; ++picked) {
            uint256 r = uint256(keccak256(abi.encode(seed, picked))) % total;
            uint256 j;
            while (r >= weights[j]) {
                r -= weights[j++];
            }
            drawn[picked] = pool[j];
            total -= weights[j];
            weights[j] = 0;
        }
    }

    /// @dev Each pool member's weight in a draw, zero when it cannot be drawn, and how many can.
    function _weights(address[] memory exclude, address[] storage assigned, bool restrict)
        private
        view
        returns (address[] memory pool, uint256[] memory weights, uint256 eligible)
    {
        pool = _pool;
        weights = new uint256[](pool.length);
        for (uint256 i; i < pool.length; ++i) {
            if ((restrict && !sapperRun[pool[i]]) || _listed(exclude, pool[i]) || _held(assigned, pool[i])) continue;
            weights[i] = _weight(_checkers[pool[i]]);
            if (weights[i] != 0) ++eligible;
        }
    }

    /// @dev The seed block's hash once a later block exists. Zero when it has aged out, after
    /// moving the seed to the current block so the draw can be made from the next one.
    function _seed(Pending storage p) private returns (bytes32 blockHash) {
        (bool arbitrum, uint64 current) = _chainBlock();
        if (current <= p.seedBlock) revert DrawNotReady(p.seedBlock);
        bool answered;
        if (arbitrum) {
            bytes memory out;
            (answered, out) =
                ARB_SYS.staticcall{gas: ARB_SYS_GAS}(abi.encodeWithSelector(0x2b407a82, uint256(p.seedBlock)));
            answered = answered && out.length == 32;
            if (answered) blockHash = abi.decode(out, (bytes32));
        }
        // A local test chain may answer ArbSys for its block number and nothing else. Its
        // `blockhash` is the chain's own exactly when both clocks agree; on a real Orbit chain an
        // aged-out seed block lands here too and must stay zero.
        if (!answered && current == block.number) blockHash = blockhash(p.seedBlock);
        if (blockHash == 0) p.seedBlock = current;
    }

    /// @dev The chain's own block number: ArbSys.arbBlockNumber() where it answers, else `block.number`.
    function _chainBlock() private view returns (bool arbitrum, uint64 number) {
        (bool ok, bytes memory out) = ARB_SYS.staticcall{gas: ARB_SYS_GAS}(abi.encodeWithSelector(0xa3b1b31d));
        if (ok && out.length == 32) return (true, uint64(abi.decode(out, (uint256))));
        return (false, uint64(block.number));
    }

    function _weight(Checker storage c) private view returns (uint256) {
        if (!_eligible(c)) return 0;
        uint256 free = c.stake - c.pending;
        uint256 cap = WEIGHT_CAP * minStake;
        return free < cap ? free : cap;
    }

    function _slash(address account, Checker storage c, bytes32 findingId) private returns (uint256 amount) {
        amount = c.stake * SLASH_BPS / BPS;
        c.stake -= amount;
        if (c.pending > c.stake) c.pending = c.stake;
        ++c.strikes;
        emit Slashed(account, findingId, amount, c.strikes);
        if (c.strikes >= MAX_STRIKES && !c.removed) {
            c.removed = true;
            _leave(account);
            emit CheckerRemoved(account);
        }
    }

    function _eligible(Checker storage c) private view returns (bool) {
        return !c.removed && c.stake - c.pending >= minStake;
    }

    function _leave(address account) private {
        uint256 slot = _poolSlot[account];
        if (slot == 0) return;
        address last = _pool[_pool.length - 1];
        _pool[slot - 1] = last;
        _poolSlot[last] = slot;
        _pool.pop();
        delete _poolSlot[account];
    }

    function _listed(address[] memory list, address a) private pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == a) return true;
        }
        return false;
    }

    function _held(address[] storage list, address a) private view returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == a) return true;
        }
        return false;
    }
}
