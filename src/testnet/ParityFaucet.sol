// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ParityToken} from "../ParityToken.sol";

/// @notice TESTNET ONLY. Hands out test PARITY once a day so anyone can try the burn auction.
contract ParityFaucet {
    ParityToken public immutable token;
    uint256 public constant AMOUNT = 5_000e18;
    mapping(address => uint256) public nextClaim;

    error TooSoon(uint256 at);

    constructor(ParityToken t) {
        token = t;
    }

    function claim() external {
        if (block.timestamp < nextClaim[msg.sender]) revert TooSoon(nextClaim[msg.sender]);
        nextClaim[msg.sender] = block.timestamp + 1 days;
        token.transfer(msg.sender, AMOUNT);
    }
}
