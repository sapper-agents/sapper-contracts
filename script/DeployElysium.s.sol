// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Deploy} from "./Deploy.s.sol";
import {SafeTreasury} from "./SafeTreasury.sol";

/// @notice Sapper's home deployment on Elysium (chain 99901): bounty pots in Elysium's USDC, Checkers
/// staking $SAPR with a minimum of 0.1% of its supply, a fresh ERC-8004 identity registry (Elysium has
/// none) and the treasury Safe, deployed first unless it already exists. The broadcasting account
/// (Sapper's admin) stays owner and is named guardian and dispute resolver.
/// Required env: SAPR_TOKEN, TREASURY_SAFE_OWNERS, SAPPER_CHECKERS (the Checker addresses Sapper runs, at
/// least three: a contract its owner has not opened draws only these). Optional env:
/// TREASURY_SAFE_THRESHOLD (default 2), TREASURY_SAFE_SALT (default 0), KEEPER (default: the one in
/// deployments/4663.json), CONTROL_ATTESTER, RATING_WINDOW, RESOLVER_WINDOW, OPEN_OPERATORS,
/// OPERATOR_SLASH_BPS, OPERATOR_MAX_OPEN_CLAIMS, DEPLOYMENT_NAME (default 99901). Claim bonds come from
/// $SAPR's supply: Critical 0.05%, High 0.02%, Medium 0.005%, Low 0.
contract DeployElysium is Deploy, SafeTreasury {
    uint256 public constant ELYSIUM = 99901;
    /// Bridged from HyperEVM; EIP-2612 permit (domain "USDC", version "1"), no EIP-3009.
    address public constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    uint256 public constant MIN_STAKE_DIVISOR = 1_000;

    error NotElysium(uint256 chainId);
    error BadToken(address token);
    error TooFewCheckers(uint256 named);

    function _config(address admin) internal view override returns (Config memory c) {
        if (block.chainid != ELYSIUM) revert NotElysium(block.chainid);
        string memory robinhood = vm.readFile(string.concat(vm.projectRoot(), "/deployments/4663.json"));

        c.settlementToken = USDC;
        if (USDC.code.length == 0 || IERC20Metadata(USDC).decimals() != 6) revert BadToken(USDC);
        c.stakeToken = _envAddress("SAPR_TOKEN");
        if (c.stakeToken.code.length == 0 || IERC20Metadata(c.stakeToken).decimals() != 18) {
            revert BadToken(c.stakeToken);
        }
        c.minStake = IERC20Metadata(c.stakeToken).totalSupply() / MIN_STAKE_DIVISOR;
        if (c.minStake == 0) revert BadToken(c.stakeToken);

        c.treasury = _predictSafe(_safeConfig());
        c.guardian = admin;
        c.resolver = admin;
        c.keeper = _envOr("KEEPER", vm.parseJsonAddress(robinhood, ".keeper"));
        c.attester = _envOr("CONTROL_ATTESTER", address(0));
        c.ratingWindow = _envOr("RATING_WINDOW", DEFAULT_RATING_WINDOW);
        c.resolverWindow = _envOr("RESOLVER_WINDOW", DEFAULT_RESOLVER_WINDOW);
        _operatorConfig(c);
        if (c.sapperCheckers.length < 3) revert TooFewCheckers(c.sapperCheckers.length);
    }

    function _prepare(Config memory c) internal override returns (Config memory) {
        _ensureSafe(_safeConfig());
        return c;
    }
}
