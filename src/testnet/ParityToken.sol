// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// @notice TESTNET ONLY. Stands in for the token, which is launched on its own. One billion, minted once. No owner, no minting, no tax, no blocklist.
contract ParityToken is ERC20, ERC20Burnable, ERC20Permit {
    constructor(address to) ERC20("Parity", "PARITY") ERC20Permit("Parity") {
        _mint(to, 1_000_000_000e18);
    }
}
