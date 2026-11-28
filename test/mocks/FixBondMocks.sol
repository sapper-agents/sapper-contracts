// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Severity} from "../../src/interfaces/ISapperBountyPot.sol";
import {SapperSettlementGate} from "../../src/SapperSettlementGate.sol";

/// 18-decimal token that owes its holders native rewards, paid only when the holder asks.
contract MockSapr is ERC20 {
    mapping(address => uint256) public earned;

    constructor() ERC20("Sapper", "SAPR") {}

    receive() external payable {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function accrue(address holder, uint256 amount) external {
        earned[holder] += amount;
    }

    function claimRewards(address to) external returns (uint256 amount) {
        amount = earned[msg.sender];
        earned[msg.sender] = 0;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "reward transfer failed");
    }
}

/// Keeps a share of every transfer, so the receiver gets less than was sent.
contract TaxedToken is ERC20 {
    constructor() ERC20("Taxed", "TAX") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) return super._update(from, to, value);
        uint256 tax = value / 10;
        super._update(from, address(0xdead), tax);
        super._update(from, to, value - tax);
    }
}

/// Answers `finding` with whatever a test wrote, in the settlement gate's own layout.
contract StubGate {
    mapping(bytes32 => SapperSettlementGate.Finding) private _findings;

    function set(
        bytes32 id,
        address client,
        SapperSettlementGate.Status status,
        Severity severity,
        uint64 reviewEndsAt,
        bytes32 rootCauseHash
    ) external {
        SapperSettlementGate.Finding storage f = _findings[id];
        f.client = client;
        f.status = status;
        f.severity = severity;
        f.reviewEndsAt = reviewEndsAt;
        f.rootCauseHash = rootCauseHash;
    }

    function finding(bytes32 id) external view returns (SapperSettlementGate.Finding memory) {
        return _findings[id];
    }
}
