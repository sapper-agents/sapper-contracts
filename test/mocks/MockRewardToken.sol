// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// Montra-style launch token: holders accrue native rewards, and each holder claims its own to any address but one.
contract MockRewardToken is ERC20 {
    mapping(address => uint256) public earned;

    constructor() ERC20("Sapper", "SAPR") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function accrue(address holder) external payable {
        earned[holder] += msg.value;
    }

    function claimRewards(address to) external returns (uint256 amount) {
        require(to != address(1), "address one");
        amount = earned[msg.sender];
        earned[msg.sender] = 0;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "payout");
    }
}
