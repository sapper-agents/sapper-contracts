// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SapperCheckerNet} from "../../src/SapperCheckerNet.sol";
import {DrawBench} from "../SapperCheckerNet.draw.t.sol";
import {MockArbSys} from "../mocks/Mocks.sol";

/// Runs only when ELYSIUM_RPC_URL is set. Reads the chain's block number and recent block hashes
/// from Elysium's own ArbSys precompile, with the two calls the checker net makes, and replays the
/// finding-id search against them. A local fork cannot execute Arbitrum's precompiles, so inside
/// the fork ArbSys is a stand-in that serves those same hashes.
contract ElysiumDrawForkTest is DrawBench {
    bool live;
    bytes precompile;
    MockArbSys arb;
    uint256 head;
    bytes32[] hashes;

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
        // A few blocks behind the tip, so every node behind the endpoint has the block.
        head = abi.decode(_arbSys(abi.encodeWithSelector(0xa3b1b31d), "latest"), (uint256)) - 8;
        for (uint256 i = TRIALS + 1; i > 0; --i) {
            hashes.push(abi.decode(_arbSys(abi.encodeWithSelector(0x2b407a82, head - i), _quantity(head)), (bytes32)));
        }
        precompile = address(100).code;
        vm.etch(address(100), address(new MockArbSys()).code);
        arb = MockArbSys(address(100));
        arb.setNumber(head);
        _deploy(10);
    }

    /// An eth_call to the real precompile on Elysium.
    function _arbSys(bytes memory data, string memory blockTag) internal returns (bytes memory) {
        return vm.rpc(
            "eth_call",
            string.concat(
                "[{\"to\":\"0x0000000000000000000000000000000000000064\",\"data\":\"",
                vm.toString(data),
                "\"},\"",
                blockTag,
                "\"]"
            )
        );
    }

    function _quantity(uint256 n) internal pure returns (string memory) {
        bytes memory digits = "0123456789abcdef";
        uint256 length;
        for (uint256 m = n; m != 0; m >>= 4) {
            ++length;
        }
        bytes memory out = new bytes(length);
        for (uint256 i = length; i > 0; --i) {
            out[i - 1] = digits[n & 0xf];
            n >>= 4;
        }
        return string.concat("0x", string(out));
    }

    function _seal(bytes32 hash) internal override {
        arb.seal(hash);
    }

    /// The newest block a claimant has seen, and the block its request then lands in.
    function _elysiumHashes(uint256 t) internal view returns (bytes32, bytes32) {
        return (hashes[t], hashes[t + 1]);
    }

    function test_elysiumIsAnOrbitChainWithRealBlockHashesToSeedFrom() public onFork {
        assertEq(block.chainid, 99901);
        assertEq(precompile, hex"fe");
        for (uint256 i; i < hashes.length; ++i) {
            assertTrue(hashes[i] != 0);
            for (uint256 j; j < i; ++j) {
                assertTrue(hashes[i] != hashes[j]);
            }
        }
    }

    function test_theSeedIsTheHashOfTheChainsOwnBlockThatHeldTheRequest() public onFork {
        bytes32 id = keccak256("finding");
        gate.open(id, 3, new address[](0));
        assertEq(net.pendingRound(id).seedBlock, head);
        vm.roll(block.number + 3);
        vm.expectRevert(abi.encodeWithSelector(SapperCheckerNet.DrawNotReady.selector, uint64(head)));
        net.draw(id);
        arb.seal(hashes[0]);
        net.draw(id);
        assertEq(net.round(id).assigned.length, 3);
    }

    function test_tryingFindingIdsAgainstElysiumBlocksNoLongerChoosesTheRound() public onFork {
        (uint256 found, uint256 captured) = _grind(_elysiumHashes);
        emit log_named_uint("rounds the search captures against the last block it saw", found);
        emit log_named_uint("of those, captured against the block the request landed in", captured);
        assertGt(found, TRIALS * 3 / 4);
        assertLt(captured, TRIALS * 3 / 10);
    }
}
