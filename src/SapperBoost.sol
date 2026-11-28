// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ISapperFindings, ISapperControl} from "./interfaces/ISapperFindings.sol";

interface IHolderRewards {
    function claimRewards(address to) external returns (uint256);
}

/// @notice Tokens locked on a contract to raise its bounty. A settled finding pays part of the
/// lock to the agents that proved it; with no finding the booster withdraws after a notice.
/// @dev Boosts on one (target, chainId) join that pool's open round at one share per token.
/// `checkpoint` closes the open round and holds every closed round for the finding, so a boost
/// made after a claim is never liable for it and a held round cannot be withdrawn until the
/// finding is paid or released. `pay` takes the severity's fraction from each held round, which
/// lowers every booster in it pro rata. A share that would go to the contract's own client,
/// owner or admin is not taken at all. Invariant: token balance >= totalBoosted + sum of owed.
/// There is no owner and no setter; tokens leave only through withdraw and collect. The token
/// must be a plain ERC-20 without transfer fees or rebasing.
contract SapperBoost is ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    enum State {
        None,
        Open,
        Paid,
        Released
    }

    struct Round {
        uint128 shares;
        uint128 assets;
        uint256 rewardSeen;
        uint256 rewardPerShare;
    }

    /// @dev Rounds below `heldUpTo` are held by an open finding; `openAt[n]` counts open findings
    /// holding rounds [0, n). Rounds below `first` are closed and empty, and loops skip them.
    struct Pool {
        Round[] rounds;
        uint128 assets;
        uint32 heldUpTo;
        uint32 first;
        mapping(uint256 => uint256) openAt;
    }

    struct Position {
        uint48 unlockAt;
        uint32[] rounds;
    }

    struct Stake {
        uint128 shares;
        uint256 rewardSeen;
    }

    struct Checkpoint {
        address target;
        uint64 chainId;
        uint32 upTo;
        uint48 at;
        State state;
    }

    uint256 public constant BPS = 10_000;
    uint256 public constant CRITICAL_BPS = 10_000;
    uint256 public constant HIGH_BPS = 2_500;
    uint256 public constant MEDIUM_BPS = 500;
    uint256 public constant CHECKERS_BPS = 1_000;

    uint8 private constant CLAIMED = 1;
    uint8 private constant CONFIRMED = 2;
    uint8 private constant SETTLED = 5;
    uint8 private constant REJECTED = 6;
    uint8 private constant EXPIRED = 7;
    uint8 private constant MEDIUM = 1;
    uint8 private constant HIGH = 2;
    uint8 private constant CRITICAL = 3;
    uint256 private constant PRECISION = 1e18;
    uint256 private constant MAX_SPAN = 36_500 days;
    uint256 private constant CLAIM_GAS = 500_000;
    uint256 private constant CONTROL_GAS = 150_000;

    IERC20 public immutable token;
    ISapperFindings public immutable gate;
    /// @notice The gate's scope registry, asked whether a payee controls the contract it would be paid for.
    ISapperControl public immutable scope;

    /// @notice Seconds between an unboost request and the first moment it can be withdrawn.
    uint256 public immutable notice;
    /// @notice Seconds a matured request stays valid. An unused request lapses and the boost
    /// keeps counting, so nobody can hold a standing right to leave at once. A hold does not
    /// stretch it: a booster whose window passes while a finding is open asks again.
    uint256 public immutable exitWindow;
    /// @notice Seconds after which a checkpoint the gate never settled can be released by anyone,
    /// and after twice which any checkpoint can. Set it no shorter than the gate's longest
    /// claim-to-settlement path.
    uint256 public immutable maxOpen;

    uint256 public totalBoosted;
    mapping(address => uint256) public owed;

    /// @notice Native currency the token paid this contract as a holder, per boosted token, scaled by 1e18.
    uint256 public rewardIndex;
    uint256 public rewardsReserved;
    mapping(address => uint256) public rewardsOwed;

    mapping(bytes32 => Pool) private _pools;
    mapping(bytes32 => mapping(address => Position)) private _positions;
    mapping(bytes32 => mapping(uint256 => mapping(address => Stake))) private _stakes;
    mapping(bytes32 => Checkpoint) private _checkpoints;

    event Boosted(
        address indexed target, uint64 indexed chainId, address indexed booster, uint256 amount, uint256 round
    );
    event UnboostRequested(address indexed target, uint64 indexed chainId, address indexed booster, uint48 unlockAt);
    event UnboostCancelled(address indexed target, uint64 indexed chainId, address indexed booster);
    event Withdrawn(address indexed target, uint64 indexed chainId, address indexed booster, uint256 amount);
    event Checkpointed(bytes32 indexed findingId, address indexed target, uint64 indexed chainId, uint256 atStake);
    event Paid(
        bytes32 indexed findingId, address indexed target, uint64 indexed chainId, uint8 severity, uint256 amount
    );
    event Released(bytes32 indexed findingId, address indexed target, uint64 indexed chainId);
    event BountyCredited(address indexed payee, bytes32 indexed findingId, uint256 amount);
    event BountyWithheld(address indexed payee, bytes32 indexed findingId, uint256 amount);
    event Collected(address indexed payee, uint256 amount);
    event RewardsAdded(uint256 amount);
    event RewardsCollected(address indexed account, uint256 amount);

    error NotAContract();
    error ZeroTarget();
    error ZeroChainId();
    error ZeroAmount();
    error BadConfig();
    error NoBoost();
    error NoNotice();
    error NoticeRunning(uint256 unlockAt);
    error NoticeLapsed(uint256 withdrawBy);
    error HeldForFinding();
    error NotClaimed(bytes32 findingId);
    error AlreadyCheckpointed(bytes32 findingId);
    error NotOpen(bytes32 findingId);
    error NotSettled(bytes32 findingId);
    error FindingStillOpen(bytes32 findingId);
    error NothingOwed();
    error RewardTransferFailed();

    constructor(address token_, address gate_, uint256 notice_, uint256 exitWindow_, uint256 maxOpen_) {
        if (token_.code.length == 0 || gate_.code.length == 0) revert NotAContract();
        if (exitWindow_ == 0 || maxOpen_ == 0 || notice_ > MAX_SPAN || exitWindow_ > MAX_SPAN || maxOpen_ > MAX_SPAN) {
            revert BadConfig();
        }
        token = IERC20(token_);
        gate = ISapperFindings(gate_);
        scope = ISapperControl(ISapperFindings(gate_).scope());
        notice = notice_;
        exitWindow = exitWindow_;
        maxOpen = maxOpen_;
    }

    receive() external payable {}

    /// @notice Locks `amount` on a contract. The contract does not have to be watched yet: a
    /// boost on one that has not opted in waits there as a request. Boosting again cancels a
    /// pending unboost request.
    function boost(address target, uint64 chainId, uint256 amount) external nonReentrant {
        if (target == address(0)) revert ZeroTarget();
        if (chainId == 0) revert ZeroChainId();
        if (amount == 0) revert ZeroAmount();
        // Whatever the token has paid so far belongs to the boosters who were here for it.
        _claimRewards();
        bytes32 key = _key(target, chainId);
        Pool storage p = _pools[key];
        Position storage pos = _positions[key][msg.sender];
        if (pos.unlockAt != 0) {
            pos.unlockAt = 0;
            emit UnboostCancelled(target, chainId, msg.sender);
        }

        if (p.rounds.length == 0) p.rounds.push();
        uint256 index = p.rounds.length - 1;
        Round storage r = p.rounds[index];
        Stake storage s = _stakes[key][index][msg.sender];
        _settle(r, s, msg.sender);
        if (s.shares == 0) pos.rounds.push(uint32(index));

        // The open round has never been paid from, so a share there is always worth one token.
        uint128 added = amount.toUint128();
        s.shares += added;
        r.shares += added;
        r.assets += added;
        p.assets += added;
        totalBoosted += amount;
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Boosted(target, chainId, msg.sender, amount, index);
    }

    /// @notice Starts the notice on the caller's whole boost on a contract. The boost keeps
    /// counting, and stays liable for findings, until it is withdrawn.
    function requestUnboost(address target, uint64 chainId) external returns (uint48 unlockAt) {
        Position storage pos = _positions[_key(target, chainId)][msg.sender];
        if (pos.rounds.length == 0) revert NoBoost();
        unlockAt = (block.timestamp + notice).toUint48();
        pos.unlockAt = unlockAt;
        emit UnboostRequested(target, chainId, msg.sender, unlockAt);
    }

    function cancelUnboost(address target, uint64 chainId) external {
        Position storage pos = _positions[_key(target, chainId)][msg.sender];
        if (pos.unlockAt == 0) revert NoNotice();
        pos.unlockAt = 0;
        emit UnboostCancelled(target, chainId, msg.sender);
    }

    /// @notice Pays out the caller's boost once the notice has run and before the exit window
    /// closes. Rounds held for an open finding stay behind, under the same request.
    function withdraw(address target, uint64 chainId) external nonReentrant returns (uint256 amount) {
        bytes32 key = _key(target, chainId);
        Pool storage p = _pools[key];
        Position storage pos = _positions[key][msg.sender];
        uint256 unlockAt = pos.unlockAt;
        if (unlockAt == 0) revert NoNotice();
        if (block.timestamp < unlockAt) revert NoticeRunning(unlockAt);
        if (block.timestamp > unlockAt + exitWindow) revert NoticeLapsed(unlockAt + exitWindow);
        _claimRewards();

        uint32[] storage mine = pos.rounds;
        uint256 n = mine.length;
        uint256 held = p.heldUpTo;
        uint256 kept;
        for (uint256 i; i < n; ++i) {
            uint32 index = mine[i];
            if (index < held) {
                mine[kept++] = index;
                continue;
            }
            Round storage r = p.rounds[index];
            Stake storage s = _stakes[key][index][msg.sender];
            _settle(r, s, msg.sender);
            uint256 part = _worth(r, s);
            r.shares -= s.shares;
            r.assets -= uint128(part);
            s.shares = 0;
            amount += part;
        }
        if (kept == n) revert HeldForFinding();
        for (uint256 i = kept; i < n; ++i) {
            mine.pop();
        }
        if (kept == 0) pos.unlockAt = 0;

        p.assets -= uint128(amount);
        totalBoosted -= amount;
        _trim(p);
        if (amount != 0) token.safeTransfer(msg.sender, amount);
        emit Withdrawn(target, chainId, msg.sender, amount);
    }

    /// @notice Records what is at stake for a finding while the gate still shows it claimed or
    /// confirmed. Anyone may call it; the keeper does, right after the claim. Boosts made from
    /// here on are not liable for this finding.
    function checkpoint(bytes32 findingId) external {
        Checkpoint storage c = _checkpoints[findingId];
        if (c.state != State.None) revert AlreadyCheckpointed(findingId);
        ISapperFindings.Finding memory f = gate.finding(findingId);
        if (f.status != CLAIMED && f.status != CONFIRMED) revert NotClaimed(findingId);

        Pool storage p = _pools[_key(f.target, f.chainId)];
        uint256 upTo = p.rounds.length;
        if (upTo != 0) {
            if (p.rounds[upTo - 1].shares == 0) --upTo;
            else p.rounds.push();
        }
        c.target = f.target;
        c.chainId = f.chainId;
        c.upTo = uint32(upTo);
        c.at = uint48(block.timestamp);
        c.state = State.Open;

        if (upTo != 0) {
            p.openAt[upTo]++;
            if (upTo > p.heldUpTo) p.heldUpTo = uint32(upTo);
        }
        emit Checkpointed(findingId, f.target, f.chainId, _atStake(p, upTo));
    }

    /// @notice Pays a settled finding from the rounds held for it, once: Critical takes all of
    /// them, High a quarter, Medium a twentieth, Low nothing. A tenth is shared equally by the
    /// confirming checkers and the rest goes to the workers by their shares. A share whose payee
    /// is the contract's client, or its owner or admin when the contract is on this chain, is
    /// left with the boosters.
    function pay(bytes32 findingId) external nonReentrant returns (uint256 amount) {
        Checkpoint storage c = _open(findingId);
        ISapperFindings.Finding memory f = gate.finding(findingId);
        if (f.status != SETTLED) revert NotSettled(findingId);
        c.state = State.Paid;

        Pool storage p = _pools[_key(c.target, c.chainId)];
        uint256 bps = _fraction(f.severity);
        uint256 due = bps == 0 ? 0 : _due(p, c.upTo, bps);
        if (due != 0) {
            (address[] memory workers, uint16[] memory workerBps, address[] memory checkers) = gate.payees(findingId);
            if (workers.length != 0 && workers.length == workerBps.length) {
                _claimRewards();
                amount = _credit(findingId, due, f.client, c, workers, workerBps, checkers);
                _take(p, c.upTo, bps, amount, due);
            }
        }
        _release(p, c.upTo);
        emit Paid(findingId, c.target, c.chainId, f.severity, amount);
    }

    /// @notice Frees the rounds held for a finding the gate rejected or expired. A checkpoint
    /// older than `maxOpen` that never settled can be released too, and one older than twice
    /// `maxOpen` can be released without asking the gate at all, so nothing the gate does or
    /// fails to do can keep boosters locked for good.
    function release(bytes32 findingId) external {
        Checkpoint storage c = _open(findingId);
        if (block.timestamp <= c.at + 2 * maxOpen) {
            uint8 status = _status(findingId);
            bool stale = status != SETTLED && block.timestamp > c.at + maxOpen;
            if (status != REJECTED && status != EXPIRED && !stale) revert FindingStillOpen(findingId);
        }
        c.state = State.Released;
        _release(_pools[_key(c.target, c.chainId)], c.upTo);
        emit Released(findingId, c.target, c.chainId);
    }

    /// @notice Sends a payee everything it is owed. Anyone may trigger it; the tokens only ever go to the payee.
    function collect(address payee) external nonReentrant returns (uint256 amount) {
        amount = owed[payee];
        if (amount == 0) revert NothingOwed();
        owed[payee] = 0;
        token.safeTransfer(payee, amount);
        emit Collected(payee, amount);
    }

    /// @notice Claims whatever the token pays this contract as a holder and assigns it, with any
    /// native currency sent here directly, to boosters in proportion to their boost. With
    /// nothing boosted the balance waits for the next call. Boosts, withdrawals and payouts do
    /// this first, so what has accrued goes to the boosters who were there for it.
    function claimTokenRewards() external nonReentrant returns (uint256 added) {
        return _claimRewards();
    }

    /// @notice Pays the caller its share of the token's holder rewards, after counting what its
    /// boost on `target` has accrued.
    function collectRewards(address target, uint64 chainId) external nonReentrant returns (uint256 amount) {
        bytes32 key = _key(target, chainId);
        Pool storage p = _pools[key];
        uint32[] storage mine = _positions[key][msg.sender].rounds;
        for (uint256 i; i < mine.length; ++i) {
            _settle(p.rounds[mine[i]], _stakes[key][mine[i]][msg.sender], msg.sender);
        }
        amount = rewardsOwed[msg.sender];
        if (amount == 0) revert NothingOwed();
        rewardsOwed[msg.sender] = 0;
        rewardsReserved -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert RewardTransferFailed();
        emit RewardsCollected(msg.sender, amount);
    }

    /// @notice Tokens boosted on a contract right now, requests in notice included.
    function boostOf(address target, uint64 chainId) external view returns (uint256) {
        return _pools[_key(target, chainId)].assets;
    }

    /// @return assets Tokens boosted on the contract.
    /// @return rounds Rounds opened so far.
    /// @return heldUpTo Rounds below this index are held for an open finding.
    function poolOf(address target, uint64 chainId)
        external
        view
        returns (uint256 assets, uint256 rounds, uint256 heldUpTo)
    {
        Pool storage p = _pools[_key(target, chainId)];
        return (p.assets, p.rounds.length, p.heldUpTo);
    }

    function roundOf(address target, uint64 chainId, uint256 index)
        external
        view
        returns (uint256 shares, uint256 assets)
    {
        Round storage r = _pools[_key(target, chainId)].rounds[index];
        return (r.shares, r.assets);
    }

    /// @return assets What the account's boost is worth now.
    /// @return held The part in rounds held for an open finding, which cannot be withdrawn yet.
    /// @return unlockAt When the notice ends, zero without a request.
    /// @return withdrawBy When the request lapses, zero without one.
    function positionOf(address account, address target, uint64 chainId)
        external
        view
        returns (uint256 assets, uint256 held, uint256 unlockAt, uint256 withdrawBy)
    {
        bytes32 key = _key(target, chainId);
        (assets, held) = _value(key, account);
        unlockAt = _positions[key][account].unlockAt;
        if (unlockAt != 0) withdrawBy = unlockAt + exitWindow;
    }

    function checkpointOf(bytes32 findingId) external view returns (Checkpoint memory) {
        return _checkpoints[findingId];
    }

    /// @notice Tokens held for an open finding. A Critical takes all of it, a High a quarter, a Medium a twentieth.
    function atStake(bytes32 findingId) external view returns (uint256) {
        Checkpoint storage c = _checkpoints[findingId];
        if (c.state != State.Open) return 0;
        return _atStake(_pools[_key(c.target, c.chainId)], c.upTo);
    }

    /// @notice Holder rewards the account could collect for its boost on `target`, in native currency.
    function pendingRewards(address account, address target, uint64 chainId) external view returns (uint256 amount) {
        bytes32 key = _key(target, chainId);
        Pool storage p = _pools[key];
        uint32[] storage mine = _positions[key][account].rounds;
        amount = rewardsOwed[account];
        for (uint256 i; i < mine.length; ++i) {
            Round storage r = p.rounds[mine[i]];
            Stake storage s = _stakes[key][mine[i]][account];
            uint256 perShare = r.rewardPerShare + (rewardIndex - r.rewardSeen) * r.assets / r.shares;
            amount += s.shares * (perShare - s.rewardSeen) / PRECISION;
        }
    }

    function _due(Pool storage p, uint256 upTo, uint256 bps) private view returns (uint256 due) {
        for (uint256 i = p.first; i < upTo; ++i) {
            due += p.rounds[i].assets * bps / BPS;
        }
    }

    /// @dev Takes `amount` of the `due` the rounds owe at `bps`, each round in proportion to its
    /// own part. The running total is scaled, not each part, so the parts sum to `amount` exactly.
    function _take(Pool storage p, uint256 upTo, uint256 bps, uint256 amount, uint256 due) private {
        if (amount == 0) return;
        uint256 seen;
        uint256 taken;
        for (uint256 i = p.first; i < upTo; ++i) {
            Round storage r = p.rounds[i];
            uint256 cut = r.assets * bps / BPS;
            if (cut == 0) continue;
            seen += cut;
            uint256 part = seen * amount / due - taken;
            if (part == 0) continue;
            _sync(r);
            r.assets -= uint128(part);
            taken += part;
        }
        p.assets -= uint128(amount);
        totalBoosted -= amount;
        _trim(p);
    }

    /// @dev A closed round never takes a deposit again, so once it is empty it can be skipped for
    /// good. The open round stays in reach however empty it is.
    function _trim(Pool storage p) private {
        uint256 first = p.first;
        uint256 open = p.rounds.length - 1;
        while (first < open && p.rounds[first].assets == 0) {
            ++first;
        }
        p.first = uint32(first);
    }

    /// @dev The whole amount is reserved although the index rounds down, so what boosters can
    /// collect never exceeds the reserve. The claim's gas is capped: a token whose claim
    /// misbehaves can waste that much and no more, and can never block a boost or a withdrawal.
    function _claimRewards() private returns (uint256 added) {
        try IHolderRewards(address(token)).claimRewards{gas: CLAIM_GAS}(address(this)) {} catch {}
        uint256 boosted = totalBoosted;
        if (boosted == 0) return 0;
        added = address(this).balance - rewardsReserved;
        uint256 perToken = added * PRECISION / boosted;
        if (perToken == 0) return 0;
        rewardIndex += perToken;
        rewardsReserved += added;
        emit RewardsAdded(added);
    }

    /// @dev The workers take every rounding remainder, so the shares sum to `due` exactly. Returns
    /// what was credited, which is `due` less the shares withheld from conflicted payees.
    function _credit(
        bytes32 findingId,
        uint256 due,
        address client,
        Checkpoint storage c,
        address[] memory workers,
        uint16[] memory workerBps,
        address[] memory checkers
    ) private returns (uint256 credited) {
        uint256 left = due;
        if (checkers.length != 0) {
            uint256 each = due * CHECKERS_BPS / (BPS * checkers.length);
            for (uint256 i; i < checkers.length; ++i) {
                credited += _owe(checkers[i], findingId, each, client, c);
            }
            left -= each * checkers.length;
        }
        uint256 toWorkers = left;
        uint256 last = workers.length - 1;
        for (uint256 i; i < last; ++i) {
            uint256 share = toWorkers * workerBps[i] / BPS;
            if (share > left) share = left;
            left -= share;
            credited += _owe(workers[i], findingId, share, client, c);
        }
        credited += _owe(workers[last], findingId, left, client, c);
    }

    function _owe(address payee, bytes32 findingId, uint256 amount, address client, Checkpoint storage c)
        private
        returns (uint256)
    {
        if (amount == 0) return 0;
        if (payee == client || _controls(c, payee)) {
            emit BountyWithheld(payee, findingId, amount);
            return 0;
        }
        owed[payee] += amount;
        emit BountyCredited(payee, findingId, amount);
        return amount;
    }

    /// @dev Only a contract on this chain can be asked who controls it. The read runs the
    /// contract's own code, so its gas is capped and a failure counts as no: a contract that
    /// misbehaves here can waste that much gas and cannot veto anyone's payout.
    function _controls(Checkpoint storage c, address payee) private view returns (bool) {
        if (c.chainId != block.chainid || address(scope) == address(0)) return false;
        try scope.controls{gas: CONTROL_GAS}(c.target, payee) returns (bool yes) {
            return yes;
        } catch {
            return false;
        }
    }

    function _release(Pool storage p, uint256 upTo) private {
        if (upTo == 0) return;
        p.openAt[upTo]--;
        uint256 held = p.heldUpTo;
        while (held != 0 && p.openAt[held] == 0) {
            --held;
        }
        p.heldUpTo = uint32(held);
    }

    function _sync(Round storage r) private {
        uint256 index = rewardIndex;
        uint256 seen = r.rewardSeen;
        if (index == seen) return;
        r.rewardSeen = index;
        if (r.shares != 0) r.rewardPerShare += (index - seen) * r.assets / r.shares;
    }

    function _settle(Round storage r, Stake storage s, address account) private {
        _sync(r);
        uint256 perShare = r.rewardPerShare;
        uint256 earned = s.shares * (perShare - s.rewardSeen) / PRECISION;
        if (earned != 0) rewardsOwed[account] += earned;
        s.rewardSeen = perShare;
    }

    function _value(bytes32 key, address account) private view returns (uint256 assets, uint256 held) {
        Pool storage p = _pools[key];
        uint32[] storage mine = _positions[key][account].rounds;
        uint256 heldUpTo = p.heldUpTo;
        for (uint256 i; i < mine.length; ++i) {
            uint256 index = mine[i];
            uint256 part = _worth(p.rounds[index], _stakes[key][index][account]);
            assets += part;
            if (index < heldUpTo) held += part;
        }
    }

    function _worth(Round storage r, Stake storage s) private view returns (uint256) {
        return uint256(s.shares) * r.assets / r.shares;
    }

    function _open(bytes32 findingId) private view returns (Checkpoint storage c) {
        c = _checkpoints[findingId];
        if (c.state != State.Open) revert NotOpen(findingId);
    }

    /// @dev A gate that reverts reads as status zero, which only the `maxOpen` path accepts.
    function _status(bytes32 findingId) private view returns (uint8) {
        try gate.finding(findingId) returns (ISapperFindings.Finding memory f) {
            return f.status;
        } catch {
            return 0;
        }
    }

    function _atStake(Pool storage p, uint256 upTo) private view returns (uint256 amount) {
        for (uint256 i = p.first; i < upTo; ++i) {
            amount += p.rounds[i].assets;
        }
    }

    function _fraction(uint8 severity) private pure returns (uint256) {
        if (severity == CRITICAL) return CRITICAL_BPS;
        if (severity == HIGH) return HIGH_BPS;
        if (severity == MEDIUM) return MEDIUM_BPS;
        return 0;
    }

    function _key(address target, uint64 chainId) private pure returns (bytes32) {
        return keccak256(abi.encode(target, chainId));
    }
}
