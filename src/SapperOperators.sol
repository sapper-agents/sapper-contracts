// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC8004Identity} from "./interfaces/IERC8004.sol";
import {ISapperOperators} from "./interfaces/ISapperOperators.sol";
import {ISapperScope} from "./interfaces/ISapperScope.sol";
import {SapperCheckerNet} from "./SapperCheckerNet.sol";
import {SapperSettlementGate} from "./SapperSettlementGate.sol";

/// @notice Outside Breaker operators. An operator stakes the checker net's stake token behind an
/// ERC-8004 agent it owns and may then claim findings at the settlement gate itself, through the
/// same bond, replay, vote and settlement path as the keeper's claims.
/// @dev The minimum stake and the exit cooldown are the checker net's, read live. A claim the
/// checkers fail by a majority costs `slashBps` of the operator's stake on top of the gate's bond,
/// so a claim bonded at nothing still has a price. Below the minimum an operator cannot claim
/// until it tops up. A finding id is derived from the operator and the bundle hash, so nobody can
/// occupy another operator's id. Stake leaves only through `unregister` and `collectSlashed`.
/// A contract is closed to outside operators until its client opens it here: closed, only the
/// keeper claims on it and only Sapper-run checkers are drawn for it.
contract SapperOperators is ISapperOperators, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @dev Counters outlive an exit, so a returning operator keeps its record.
    struct Operator {
        uint256 agentId;
        uint256 stake;
        uint64 unlockAt;
        bool registered;
        bool listed;
        uint32 openClaims;
        uint32 claims;
        uint32 settled;
        uint32 slashes;
    }

    struct Claim {
        address operator;
        bool open;
    }

    struct Opening {
        address client;
        uint64 optedInAt;
    }

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_SLASH_BPS = 5_000;

    SapperSettlementGate public immutable gate;
    SapperCheckerNet public immutable checkerNet;
    ISapperScope public immutable scope;
    IERC20 public immutable stakeToken;
    IERC8004Identity public immutable identity;

    uint16 public slashBps = 1_000;
    uint32 public maxOpenClaims = 4;
    /// @dev Every operator's stake, slashed stake excluded.
    uint256 public totalStaked;
    /// @dev Slashed stake not yet sent to the checker net's treasury.
    uint256 public slashed;

    address[] private _list;
    mapping(address => Operator) private _operators;
    mapping(bytes32 => Claim) private _claims;
    /// @dev Who opened a target and under which opt-in, so a target that is opted in again, by the
    /// same client or another, starts closed.
    mapping(address => mapping(uint64 => Opening)) private _openings;

    event Registered(address indexed operator, uint256 indexed agentId, uint256 stake);
    event StakeAdded(address indexed operator, uint256 amount, uint256 total);
    event ClaimSubmitted(
        bytes32 indexed findingId, address indexed operator, address indexed target, uint64 chainId, bytes32 bundleHash
    );
    event ClaimClosed(
        bytes32 indexed findingId, address indexed operator, SapperSettlementGate.Status status, uint256 slashed
    );
    event Slashed(address indexed operator, bytes32 indexed findingId, uint256 amount, uint256 remaining);
    event UnregisterRequested(address indexed operator, uint64 unlockAt);
    event UnregisterCancelled(address indexed operator);
    event Unregistered(address indexed operator, uint256 amount);
    event SlashedCollected(address indexed treasury, uint256 amount);
    event OpenSet(address indexed target, uint64 indexed chainId, address indexed client, bool open);
    event SlashBpsSet(uint16 slashBps);
    event MaxOpenClaimsSet(uint32 maxOpenClaims);

    error ZeroAddress();
    error ZeroAmount();
    error AlreadyRegistered();
    error NotRegistered();
    error NotAgentOwner(uint256 agentId);
    error BelowMinimumStake(uint256 stake, uint256 minimum);
    error Unregistering(uint64 unlockAt);
    error NotUnregistering();
    error CooldownActive(uint64 unlockAt);
    error OpenClaims(uint32 openClaims);
    error TooManyOpenClaims(uint32 openClaims);
    error ClaimNotOpen(bytes32 findingId);
    error ClaimStillOpen(bytes32 findingId);
    error NotClient();
    error NotOpen(address target, uint64 chainId);
    error BadConfig();
    error NoRenounce();

    constructor(address gate_, address owner_) Ownable(owner_) {
        if (gate_ == address(0)) revert ZeroAddress();
        gate = SapperSettlementGate(gate_);
        checkerNet = SapperCheckerNet(address(gate.checkerNet()));
        scope = gate.scope();
        stakeToken = checkerNet.stakeToken();
        identity = IERC8004Identity(gate.validation().getIdentityRegistry());
    }

    /// @notice Opens one of the caller's in-scope contracts to outside operators, or closes it
    /// again. Open, registered operators may claim on it and any staked checker may be drawn for
    /// its findings, which means a drawn checker receives the reproduction to replay. Closing
    /// applies to later claims; rounds already requested keep their checkers.
    function setOpen(address target, uint64 chainId, bool open) external {
        ISapperScope.Entry memory e = scope.entry(target, chainId);
        if (!e.active || e.client != msg.sender) revert NotClient();
        _openings[target][chainId] = open ? Opening(msg.sender, e.optedInAt) : Opening(address(0), 0);
        emit OpenSet(target, chainId, msg.sender, open);
    }

    /// @notice Registers the caller as an operator behind `agentId`, an ERC-8004 agent it owns,
    /// with at least the checker net's minimum stake.
    function register(uint256 agentId, uint256 amount) external nonReentrant {
        Operator storage o = _operators[msg.sender];
        if (o.registered) revert AlreadyRegistered();
        if (identity.ownerOf(agentId) != msg.sender) revert NotAgentOwner(agentId);
        uint256 minimum = minStake();
        if (amount < minimum) revert BelowMinimumStake(amount, minimum);
        o.agentId = agentId;
        o.stake = amount;
        o.registered = true;
        if (!o.listed) {
            o.listed = true;
            _list.push(msg.sender);
        }
        totalStaked += amount;
        stakeToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Registered(msg.sender, agentId, amount);
    }

    function addStake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Operator storage o = _operators[msg.sender];
        if (!o.registered) revert NotRegistered();
        o.stake += amount;
        totalStaked += amount;
        stakeToken.safeTransferFrom(msg.sender, address(this), amount);
        emit StakeAdded(msg.sender, amount, o.stake);
    }

    /// @notice Claims a finding at the gate with the caller as its Breaker operator. The caller
    /// posts its bond at the gate first, under `findingIdOf(caller, bundleHash)`.
    function claim(address target, uint64 chainId, uint64 forkBlock, bytes32 bundleHash)
        external
        nonReentrant
        returns (bytes32 findingId)
    {
        Operator storage o = _operators[msg.sender];
        if (!o.registered) revert NotRegistered();
        if (o.unlockAt != 0) revert Unregistering(o.unlockAt);
        uint256 minimum = minStake();
        if (o.stake < minimum) revert BelowMinimumStake(o.stake, minimum);
        if (o.openClaims >= maxOpenClaims) revert TooManyOpenClaims(o.openClaims);
        if (identity.ownerOf(o.agentId) != msg.sender) revert NotAgentOwner(o.agentId);
        if (!isOpen(target, chainId)) revert NotOpen(target, chainId);

        findingId = findingIdOf(msg.sender, bundleHash);
        _claims[findingId] = Claim(msg.sender, true);
        ++o.openClaims;
        ++o.claims;
        emit ClaimSubmitted(findingId, msg.sender, target, chainId, bundleHash);
        gate.claim(findingId, target, chainId, forkBlock, bundleHash, msg.sender, o.agentId, 0);
    }

    /// @notice Closes a claim the gate has settled, rejected or expired, and slashes its operator
    /// when a majority of the checkers failed the replay. Anyone may call it.
    function close(bytes32 findingId) external {
        Claim storage c = _claims[findingId];
        if (!c.open) revert ClaimNotOpen(findingId);
        SapperSettlementGate.Status status = gate.status(findingId);
        if (
            status != SapperSettlementGate.Status.Settled && status != SapperSettlementGate.Status.Rejected
                && status != SapperSettlementGate.Status.Expired
        ) revert ClaimStillOpen(findingId);
        c.open = false;
        Operator storage o = _operators[c.operator];
        --o.openClaims;
        if (status == SapperSettlementGate.Status.Settled) ++o.settled;

        uint256 cut;
        SapperCheckerNet.Round memory r = checkerNet.round(findingId);
        if (r.finalized && !r.confirmed && r.consensus.length != 0) {
            cut = o.stake * slashBps / BPS;
            o.stake -= cut;
            totalStaked -= cut;
            slashed += cut;
            ++o.slashes;
            emit Slashed(c.operator, findingId, cut, o.stake);
        }
        emit ClaimClosed(findingId, c.operator, status, cut);
    }

    /// @notice Starts the exit cooldown, the checker net's unstake cooldown. Needs every claim
    /// closed, and stops new claims until it is cancelled.
    function requestUnregister() external {
        Operator storage o = _operators[msg.sender];
        if (!o.registered) revert NotRegistered();
        if (o.unlockAt != 0) revert Unregistering(o.unlockAt);
        if (o.openClaims != 0) revert OpenClaims(o.openClaims);
        o.unlockAt = uint64(block.timestamp) + checkerNet.cooldown();
        emit UnregisterRequested(msg.sender, o.unlockAt);
    }

    function cancelUnregister() external {
        Operator storage o = _operators[msg.sender];
        if (o.unlockAt == 0) revert NotUnregistering();
        o.unlockAt = 0;
        emit UnregisterCancelled(msg.sender);
    }

    function unregister() external nonReentrant {
        Operator storage o = _operators[msg.sender];
        if (o.unlockAt == 0) revert NotUnregistering();
        if (block.timestamp < o.unlockAt) revert CooldownActive(o.unlockAt);
        uint256 amount = o.stake;
        o.stake = 0;
        o.agentId = 0;
        o.unlockAt = 0;
        o.registered = false;
        totalStaked -= amount;
        stakeToken.safeTransfer(msg.sender, amount);
        emit Unregistered(msg.sender, amount);
    }

    /// @notice Sends slashed stake to the checker net's treasury. Anyone may call it.
    function collectSlashed() external nonReentrant returns (uint256 amount) {
        amount = slashed;
        slashed = 0;
        address to = checkerNet.treasury();
        stakeToken.safeTransfer(to, amount);
        emit SlashedCollected(to, amount);
    }

    /// @dev Ownership moves only to an owner that accepts it, so there is always one.
    function renounceOwnership() public view override onlyOwner {
        revert NoRenounce();
    }

    function setSlashBps(uint16 slashBps_) external onlyOwner {
        if (slashBps_ > MAX_SLASH_BPS) revert BadConfig();
        slashBps = slashBps_;
        emit SlashBpsSet(slashBps_);
    }

    function setMaxOpenClaims(uint32 maxOpenClaims_) external onlyOwner {
        if (maxOpenClaims_ == 0) revert BadConfig();
        maxOpenClaims = maxOpenClaims_;
        emit MaxOpenClaimsSet(maxOpenClaims_);
    }

    /// @notice Whether `target` is open to outside operators: its client opened it under the
    /// opt-in that is still in force.
    function isOpen(address target, uint64 chainId) public view returns (bool) {
        Opening memory o = _openings[target][chainId];
        if (o.client == address(0)) return false;
        ISapperScope.Entry memory e = scope.entry(target, chainId);
        return e.active && e.client == o.client && e.optedInAt == o.optedInAt;
    }

    function minStake() public view returns (uint256) {
        return checkerNet.minStake();
    }

    function findingIdOf(address operator, bytes32 bundleHash) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), operator, bundleHash));
    }

    /// @notice Whether `operator` could claim now. An agent the identity registry no longer
    /// knows counts as not owned.
    function canClaim(address operator) external view returns (bool) {
        Operator storage o = _operators[operator];
        if (!o.registered || o.unlockAt != 0 || o.stake < minStake() || o.openClaims >= maxOpenClaims) return false;
        try identity.ownerOf(o.agentId) returns (address agentOwner) {
            return agentOwner == operator;
        } catch {
            return false;
        }
    }

    function operatorOf(address operator) external view returns (Operator memory) {
        return _operators[operator];
    }

    function claimOf(bytes32 findingId) external view returns (Claim memory) {
        return _claims[findingId];
    }

    /// @notice Every address that ever registered, in order of first registration.
    function operatorCount() external view returns (uint256) {
        return _list.length;
    }

    function operatorAt(uint256 index) external view returns (address) {
        return _list[index];
    }
}
