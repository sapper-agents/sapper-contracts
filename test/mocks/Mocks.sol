// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SapperBountyPot} from "../../src/SapperBountyPot.sol";

interface ITokenReceiver {
    function onTokenReceived(address from, uint256 amount) external;
}

/// Six-decimal permit token with an issuer-style blocklist (a blocked account can neither send nor
/// receive) and opt-in receiver hooks, so a recipient contract can refuse a transfer.
contract MockUSDG is ERC20, ERC20Permit {
    mapping(address => bool) public blocked;
    mapping(address => bool) public hooked;

    error Blocked(address account);

    constructor() ERC20("Global Dollar", "USDG") ERC20Permit("Global Dollar") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address account, bool value) external {
        blocked[account] = value;
    }

    function setHooked(address account, bool value) external {
        hooked[account] = value;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blocked[from]) revert Blocked(from);
        if (blocked[to]) revert Blocked(to);
        super._update(from, to, value);
        if (hooked[to]) ITokenReceiver(to).onTokenReceived(from, value);
    }
}

/// A payee contract that refuses incoming tokens until told otherwise.
contract RejectingPayee is ITokenReceiver {
    bool public accepts;

    function setAccepts(bool value) external {
        accepts = value;
    }

    function onTokenReceived(address, uint256) external view {
        if (!accepts) revert("rejected");
    }

    function withdraw(SapperBountyPot pot, uint256 amount) external {
        pot.withdrawEarnings(amount);
    }
}

contract MockIdentity is ERC721 {
    uint256 public nextId = 1;

    constructor() ERC721("AgentIdentity", "AGENT") {}

    function register() external returns (uint256 agentId) {
        agentId = nextId++;
        _mint(msg.sender, agentId);
    }
}

contract OwnedTarget {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }
}

contract AdminTarget {
    address public admin;

    constructor(address admin_) {
        admin = admin_;
    }
}

contract RoleTarget is AccessControl {
    constructor(address admin_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
    }
}

contract RevertingTarget {
    fallback() external {
        revert("nope");
    }
}

contract ShortReturnTarget {
    fallback() external {
        assembly {
            mstore(0, 1)
            return(31, 1)
        }
    }
}

/// Returns `account` with a high bit set, which must not decode as `account`.
contract DirtyReturnTarget {
    address public immutable account;

    constructor(address account_) {
        account = account_;
    }

    fallback() external {
        uint256 word = uint256(uint160(account)) | (1 << 200);
        assembly {
            mstore(0, word)
            return(0, 32)
        }
    }
}

contract Wallet1271 {
    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(hash, sig);
        return err == ECDSA.RecoverError.NoError && recovered == signer ? this.isValidSignature.selector : bytes4(0);
    }
}

/// Stand-in for $SAPR on Elysium: 18 decimals and 1B supply to the deployer, like a Montra launch token.
contract MockSapr is ERC20 {
    constructor() ERC20("Sapper", "SAPR") {
        _mint(msg.sender, 1_000_000_000e18);
    }
}

/// Safe 1.4.1's proxy factory, reduced to what the treasury script needs: the same CREATE2 address rule.
contract MockSafeFactory {
    function proxyCreationCode() external pure returns (bytes memory) {
        return type(MockSafe).creationCode;
    }

    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy)
    {
        bytes32 salt = keccak256(abi.encodePacked(keccak256(initializer), saltNonce));
        bytes memory code = abi.encodePacked(type(MockSafe).creationCode, uint256(uint160(singleton)));
        assembly {
            proxy := create2(0, add(code, 0x20), mload(code), salt)
        }
        require(proxy != address(0), "create2 failed");
        (bool ok,) = proxy.call(initializer);
        require(ok, "setup failed");
    }
}

contract MockSafe {
    address[] private _owners;
    uint256 private _threshold;

    constructor(address) {}

    function setup(
        address[] calldata owners,
        uint256 threshold,
        address,
        bytes calldata,
        address,
        address,
        uint256,
        address payable
    ) external {
        require(_threshold == 0, "already set up");
        _owners = owners;
        _threshold = threshold;
    }

    function getOwners() external view returns (address[] memory) {
        return _owners;
    }

    function getThreshold() external view returns (uint256) {
        return _threshold;
    }
}

/// Stands in for Arbitrum's ArbSys precompile at address(100): the chain's own block number and
/// the hashes of its last 256 blocks, which `block.number` and `blockhash` do not give on Orbit.
contract MockArbSys {
    uint256 public number;
    mapping(uint256 => bytes32) public hashes;

    error InvalidBlockNumber(uint256 requested, uint256 current);

    function arbBlockNumber() external view returns (uint256) {
        return number;
    }

    function arbBlockHash(uint256 n) external view returns (bytes32) {
        if (n >= number || n + 256 < number) revert InvalidBlockNumber(n, number);
        return hashes[n];
    }

    function setNumber(uint256 n) external {
        number = n;
    }

    /// Seals the current block with `hash` and starts the next one.
    function seal(bytes32 hash) external {
        hashes[number] = hash;
        ++number;
    }
}

/// What a local anvil chain puts at address(100) for chain ids it knows as Arbitrum: the block
/// number, and an error for every other call.
contract NumberOnlyArbSys {
    function arbBlockNumber() external view returns (uint256) {
        return block.number;
    }
}

/// ArbSys for a fork of an Orbit chain, where address(100) holds only the precompile's marker byte
/// and the fork's own blocks are the chain's: both calls answered from the fork's clock.
contract ForkArbSys {
    error InvalidBlockNumber(uint256 requested, uint256 current);

    function arbBlockNumber() external view returns (uint256) {
        return block.number;
    }

    function arbBlockHash(uint256 n) external view returns (bytes32) {
        if (n >= block.number || n + 256 < block.number) revert InvalidBlockNumber(n, block.number);
        return blockhash(n);
    }
}

