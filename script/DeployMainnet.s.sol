// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityBook} from "../src/ParityBook.sol";
import {ParityOrders} from "../src/ParityOrders.sol";
import {ParityTimelock} from "../src/ParityTimelock.sol";
import {ParityToken} from "../src/ParityToken.sol";
import {BurnAuction} from "../src/BurnAuction.sol";
import {PositionRenderer} from "../src/PositionRenderer.sol";
import {ITydroPool} from "../src/interfaces/ITydroPool.sol";

library Ink {
    ITydroPool internal constant TYDRO = ITydroPool(0x2816cf15F6d2A220E789aA011D5EE4eB6c47FEbA);
    address internal constant USDC = 0x2D270e6886d130D724215A266106e6832161EAEd;

    /// @dev Sized against Tydro's USDC market on 30 December 2026: 19.9M supplied, 8.4M of it idle. That day its borrow rate was
    ///      a flat 6.30% however much is borrowed, so only Tydro's admins could move it. The guardian should pause when they do.
    function settings() internal pure returns (ParityBook.Params memory) {
        return ParityBook.Params({
            width: 0.1e18,
            feeRate: 0.002e18,
            feeShare: 0.5e18,
            vol: 0.08e18,
            ceiling: 0.2e18,
            maxUtil: 0.4e18,
            maxEarn: 0.045e18,
            minBorrow: 0.06e18,
            maxLock: 500_000e6,
            maxDeposit: 250_000e6,
            maxCap: 500_000e6
        });
    }
}

/// @notice Step one. The oracle needs just over a week of readings before anything can be priced: poke it at least daily.
contract DeployOracle is Script {
    function run() external returns (RateOracle oracle) {
        require(block.chainid == 57073, "Ink only");
        vm.startBroadcast();
        oracle = new RateOracle(Ink.TYDRO, 24 hours, 7);
        oracle.poke(Ink.USDC);
        vm.stopBroadcast();
    }
}

/// @notice Step two, any time after step one. USDC only. Deposits work at once, so the first money can have settled by the
///         time the oracle has its week of readings and positions can open.
contract DeployMainnet is Script {
    uint256 internal constant DEPOSIT_CAP = 250_000e6;

    function run() external {
        address admin = vm.envAddress("ADMIN"); // proposes changes, 48 hours ahead. Should be a multisig
        address guardian = vm.envAddress("GUARDIAN"); // can stop new positions
        address treasury = vm.envAddress("TREASURY"); // receives the one billion PARITY
        RateOracle oracle = RateOracle(vm.envAddress("ORACLE"));
        check(oracle);
        vm.startBroadcast();
        (ParityBook book, ParityOrders orders, BurnAuction auction, ParityTimelock timelock) = deploy(oracle, admin, guardian, treasury);
        vm.stopBroadcast();

        string memory j = "d";
        string memory k = "USDC";
        vm.serializeAddress(k, "asset", address(book.asset()));
        vm.serializeAddress(k, "book", address(book));
        string memory list = vm.serializeString("m", k, vm.serializeAddress(k, "vault", address(book.vault())));
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeUint(j, "block", block.number);
        vm.serializeAddress(j, "timelock", address(timelock));
        vm.serializeAddress(j, "token", address(auction.token()));
        vm.serializeAddress(j, "auction", address(auction));
        vm.serializeAddress(j, "tydro", address(oracle.pool()));
        vm.serializeAddress(j, "oracle", address(oracle));
        vm.serializeAddress(j, "orders", address(orders));
        vm.serializeAddress(j, "renderer", address(book.renderer()));
        vm.writeJson(vm.serializeString(j, "markets", list), "./deployments/ink.json");
    }

    /// @dev The oracle decides every payout and can never be replaced, so its code must be exactly the code in this repository.
    ///      It has no owner, so with this code nobody can have put false readings in it.
    function check(RateOracle oracle) public {
        require(address(oracle).codehash == address(new RateOracle(Ink.TYDRO, 24 hours, 7)).codehash, "not our oracle");
    }

    function deploy(RateOracle oracle, address admin, address guardian, address treasury)
        public
        returns (ParityBook book, ParityOrders orders, BurnAuction auction, ParityTimelock timelock)
    {
        require(block.chainid == 57073, "Ink only");
        require(oracle.pool() == Ink.TYDRO && oracle.window() == 24 hours && oracle.anchorDays() == 7, "wrong oracle");
        require(oracle.count(Ink.USDC) != 0, "no readings yet");
        address aToken = Ink.TYDRO.getReserveData(Ink.USDC).aTokenAddress;
        require(IERC20Metadata(Ink.USDC).decimals() == 6, "decimals");

        timelock = new ParityTimelock(admin);
        address[] memory fees = new address[](1);
        fees[0] = Ink.USDC;
        auction = new BurnAuction(new ParityToken(treasury), 1_000_000e18, fees);
        book = new ParityBook(
            IERC20Metadata(Ink.USDC), IERC20(aToken), oracle, DEPOSIT_CAP, address(timelock), guardian, address(auction), new PositionRenderer(), Ink.settings()
        );
        ParityBook[] memory books = new ParityBook[](1);
        books[0] = book;
        orders = new ParityOrders(books);
    }
}
