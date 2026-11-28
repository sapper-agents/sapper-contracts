// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {SapperSettlementGate} from "../src/SapperSettlementGate.sol";
import {SapperReceiptLog} from "../src/SapperReceiptLog.sol";
import {SapperOperators} from "../src/SapperOperators.sol";
import {Fixture} from "./Fixture.sol";

contract OwnershipTest is Fixture {
    /// Renouncing would leave a contract without the owner that sets its keeper, treasury, windows and Checkers.
    function test_ownershipMovesOnlyToAnOwnerThatAccepts() public {
        address log = address(new SapperReceiptLog(owner, keeper));
        address operators = address(new SapperOperators(address(gate), owner));
        address[7] memory owned =
            [address(scope), address(burn), address(pot), address(net), address(gate), log, operators];
        address next = makeAddr("next owner");

        for (uint256 i; i < owned.length; ++i) {
            Ownable2Step c = Ownable2Step(owned[i]);
            vm.prank(owner);
            vm.expectRevert(SapperSettlementGate.NoRenounce.selector);
            c.renounceOwnership();
            assertEq(c.owner(), owner);

            vm.prank(next);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, next));
            c.renounceOwnership();

            vm.prank(owner);
            c.transferOwnership(next);
            assertEq(c.owner(), owner);
            vm.prank(next);
            c.acceptOwnership();
            assertEq(c.owner(), next);
        }
    }
}
