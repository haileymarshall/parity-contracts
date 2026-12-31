// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {ParityTimelock} from "src/ParityTimelock.sol";

contract Target { bool public paused = true; function setPaused(bool p) external { paused = p; } }

contract TimelockLongDelayTest is Test {
    function test_aChangeCannotBeKeptPastMost() public {
        address gov = address(0xA11CE);
        ParityTimelock tl = new ParityTimelock(gov);
        Target t = new Target();
        bytes memory data = abi.encodeCall(Target.setPaused, (false));
        vm.prank(gov);
        // A wait longer than MOST should be refused; it is accepted.
        try tl.schedule(address(t), 0, data, 0, 0, 365 days) {} catch { return; }
        vm.warp(block.timestamp + 365 days);
        vm.prank(address(0xE7E));
        tl.execute(address(t), 0, data, 0, 0);
        assertTrue(t.paused(), "a change announced a year ahead was carried out by an outsider");
    }
}
