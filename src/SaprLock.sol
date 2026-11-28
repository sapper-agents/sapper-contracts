// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {VestingWallet} from "@openzeppelin/contracts/finance/VestingWallet.sol";
import {VestingWalletCliff} from "@openzeppelin/contracts/finance/VestingWalletCliff.sol";

/// @notice The holder-rewards side of a Montra launch token: pays what the caller has earned to `to`.
interface IHolderRewards {
    function claimRewards(address to) external returns (uint256 amount);
}

/// @notice Team $SAPR on a public schedule. Nothing vests before the cliff; from then on the vested amount follows a
/// straight line from the start to the end, and anyone can release it to the beneficiary (the owner). Nothing can
/// revoke the schedule or return tokens early. The owner keeps VestingWallet's own powers: naming a new beneficiary,
/// or renouncing, which leaves everything unreleased in the lock for good.
contract SaprLock is VestingWalletCliff {
    IERC20 public immutable token;

    event RewardsClaimed(address indexed to, uint256 amount);

    error ZeroToken();
    error NoBeneficiary();

    /// @param startTimestamp When vesting starts; zero means the block the lock is deployed in.
    constructor(IERC20 token_, address beneficiary, uint64 startTimestamp, uint64 cliffSeconds, uint64 durationSeconds)
        VestingWallet(beneficiary, startTimestamp == 0 ? uint64(block.timestamp) : startTimestamp, durationSeconds)
        VestingWalletCliff(cliffSeconds)
    {
        if (address(token_) == address(0)) revert ZeroToken();
        token = token_;
    }

    /// @notice Pays the holder rewards the locked tokens have earned straight to the beneficiary. They are income
    /// from the tokens, so they never vest. Anyone may call it; it reverts for a token without holder rewards.
    function claimRewards() external returns (uint256 amount) {
        address to = owner();
        if (to == address(0)) revert NoBeneficiary();
        amount = IHolderRewards(address(token)).claimRewards(to);
        emit RewardsClaimed(to, amount);
    }
}
