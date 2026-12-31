// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @notice Every change of settings waits at least 48 hours in public. Nobody can shorten that, not even with a change, nor
///         stretch it past 30 days, nor announce one further ahead than that. A change that is not carried out within
///         three days of being ready is void, so an old one, such as lifting a pause, cannot be kept for later.
contract ParityTimelock is TimelockController {
    uint256 public constant LEAST = 48 hours;
    uint256 public constant MOST = 30 days;
    uint256 public constant LIFE = 3 days;

    error TooFarAhead();

    /// @param proposer Announces changes. Anyone may carry them out once the wait is over.
    constructor(address proposer) TimelockController(LEAST, _one(proposer), _one(address(0)), address(0)) {}

    function getMinDelay() public view override returns (uint256) {
        uint256 delay = super.getMinDelay();
        return delay < LEAST ? LEAST : delay > MOST ? MOST : delay;
    }

    function schedule(address target, uint256 value, bytes calldata data, bytes32 predecessor, bytes32 salt, uint256 delay)
        public
        override
    {
        if (delay > MOST) revert TooFarAhead();
        super.schedule(target, value, data, predecessor, salt, delay);
    }

    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) public override {
        if (delay > MOST) revert TooFarAhead();
        super.scheduleBatch(targets, values, payloads, predecessor, salt, delay);
    }

    function getOperationState(bytes32 id) public view override returns (OperationState state) {
        state = super.getOperationState(id);
        if (state == OperationState.Ready && block.timestamp > getTimestamp(id) + LIFE) return OperationState.Unset;
    }

    function _one(address a) private pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }
}
