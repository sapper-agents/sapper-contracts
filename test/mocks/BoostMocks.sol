// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ISapperFindings} from "../../src/interfaces/ISapperFindings.sol";

/// Plain 18-decimal token: no permit, no transfer fee, no holder rewards.
contract MockSapr is ERC20 {
    constructor() ERC20("Sapper", "SAPR") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// A token that pays its holders in native currency, which a contract has to claim itself.
contract MockRewardSapr is MockSapr {
    mapping(address => uint256) public earned;

    function accrue(address holder) external payable {
        earned[holder] += msg.value;
    }

    function claimRewards(address to) external returns (uint256 amount) {
        amount = earned[msg.sender];
        earned[msg.sender] = 0;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "reward transfer failed");
    }
}

/// Findings whose status, severity and payees a test sets directly.
contract MockFindings is ISapperFindings {
    mapping(bytes32 => Finding) private _findings;
    mapping(bytes32 => address[]) private _checkers;
    bool public down;
    bool public payeesDown;
    address public scope;

    function setScope(address scope_) external {
        scope = scope_;
    }

    function setClient(bytes32 id, address client) external {
        _findings[id].client = client;
    }

    function open(bytes32 id, address target, uint64 chainId) external {
        _findings[id].target = target;
        _findings[id].chainId = chainId;
        _findings[id].status = 1;
    }

    function set(bytes32 id, uint8 status, uint8 severity) external {
        _findings[id].status = status;
        _findings[id].severity = severity;
    }

    function setPayees(bytes32 id, address[] calldata workers, uint16[] calldata workerBps, address[] calldata checkers)
        external
    {
        _findings[id].workers = workers;
        _findings[id].workerBps = workerBps;
        _checkers[id] = checkers;
    }

    function setDown(bool value) external {
        down = value;
    }

    function setPayeesDown(bool value) external {
        payeesDown = value;
    }

    function finding(bytes32 id) external view returns (Finding memory) {
        require(!down, "gate down");
        return _findings[id];
    }

    function payees(bytes32 id) external view returns (address[] memory, uint16[] memory, address[] memory) {
        require(!down && !payeesDown, "gate down");
        return (_findings[id].workers, _findings[id].workerBps, _checkers[id]);
    }
}

/// A contract whose owner can hand it on, and whose owner() can be made to burn all the gas it is given.
contract HandoverTarget {
    address public current;
    bool public burning;

    constructor(address owner_) {
        current = owner_;
    }

    function owner() external view returns (address) {
        while (burning) {}
        return current;
    }

    function handOver(address next) external {
        require(msg.sender == current, "not owner");
        current = next;
    }

    function setBurning(bool value) external {
        burning = value;
    }
}

/// A control check a test answers directly.
contract MockControl {
    mapping(address => mapping(address => bool)) public controls;

    function set(address target, address account, bool value) external {
        controls[target][account] = value;
    }
}
