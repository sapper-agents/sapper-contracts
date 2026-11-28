// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ElysiumFlow} from "../ElysiumFlow.sol";
import {ISafe} from "../../script/SafeTreasury.sol";

/// Runs only when ELYSIUM_RPC_URL is set: the Elysium deploy script, with the treasury Safe from the real
/// Safe 1.4.1 factory, and a full settlement against Elysium's real USDC (permit included), with a stand-in
/// for $SAPR.
contract ElysiumForkTest is ElysiumFlow {
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    bool live;

    modifier onFork() {
        if (!live) {
            vm.skip(true);
            return;
        }
        _;
    }

    function setUp() public {
        string memory url = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        live = true;
        _deployElysium("elysium-fork", "99901-fork-test");
    }

    function _usdc(address to, uint256 amount) internal override {
        deal(USDC, to, amount);
    }

    function test_usdcAndPermit2MatchAssumptions() public onFork {
        assertEq(block.chainid, 99901);
        assertEq(IERC20Metadata(USDC).symbol(), "USDC");
        assertEq(IERC20Metadata(USDC).decimals(), 6);
        assertGt(PERMIT2.code.length, 0);
        assertEq(ISafe(treasury).getThreshold(), 2);
        assertEq(ISafe(treasury).getOwners().length, 3);
    }

    function test_settlesAFindingOnElysium() public onFork {
        _runFlow();
    }
}
