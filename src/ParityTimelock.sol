// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @notice Every change of settings waits at least 48 hours in public. Nobody can shorten that, not even with a change.
contract ParityTimelock is TimelockController {
    uint256 public constant LEAST = 48 hours;

    /// @param proposer Announces changes. Anyone may carry them out once the wait is over.
    constructor(address proposer) TimelockController(LEAST, _one(proposer), _one(address(0)), address(0)) {}

    function getMinDelay() public view override returns (uint256) {
        uint256 delay = super.getMinDelay();
        return delay < LEAST ? LEAST : delay;
    }

    function _one(address a) private pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }
}
