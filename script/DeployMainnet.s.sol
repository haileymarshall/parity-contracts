// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityBook} from "../src/ParityBook.sol";
import {ParityOrders} from "../src/ParityOrders.sol";
import {ParityTimelock} from "../src/ParityTimelock.sol";
import {BurnAuction} from "../src/BurnAuction.sol";
import {PositionRenderer} from "../src/PositionRenderer.sol";
import {MorphoPool} from "../src/MorphoPool.sol";
import {ILendingPool} from "../src/interfaces/ILendingPool.sol";
import {IMorpho} from "../src/interfaces/IMorpho.sol";

library Robinhood {
    IMorpho internal constant MORPHO = IMorpho(0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010);
    /// @dev USDG lent against USDe, up to 91.5% of its worth.
    bytes32 internal constant MARKET = 0xc845da65a020ddca5f132efa8fea79676d8edfdea504226a4c01e7a9e34cddd6;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    /// @dev Sized against the market on 31 December 2026: 390M supplied, 39.7M of it idle, a borrow rate of 3.97%. In the 90 days
    ///      before, a day cost between 3.95% and 6.2% a year, 4.4% on average, with moments above 8%. Nobody sets the rate: it follows
    ///      how much of the market is borrowed.
    function settings() internal pure returns (ParityBook.Params memory) {
        return ParityBook.Params({
            width: 0.1e18,
            feeRate: 0.002e18,
            feeShare: 0.5e18,
            vol: 0.08e18,
            ceiling: 0.2e18,
            maxUtil: 0.4e18,
            maxEarn: 0.045e18,
            minBorrow: 0.04e18,
            maxLock: 500_000e6,
            maxDeposit: 100_000e6, // COVER keeps a tenth of it in the vault, whoever of the depositors is left
            maxCap: 500_000e6
        });
    }
}

/// @notice Step one. The oracle needs just over a week of readings before anything can be priced: poke it at least daily.
contract DeployOracle is Script {
    function run() external returns (MorphoPool pool, RateOracle oracle) {
        require(block.chainid == 4663, "Robinhood Chain only");
        vm.startBroadcast();
        pool = new MorphoPool(Robinhood.MORPHO, Robinhood.MARKET);
        oracle = new RateOracle(pool, 24 hours, 7);
        oracle.poke(Robinhood.USDG);
        vm.stopBroadcast();
    }
}

/// @notice Step two, any time after step one. USDG only. Deposits work at once, so the first money can have settled by the
///         time the oracle has its week of readings and positions can open.
contract DeployMainnet is Script {
    uint256 internal constant DEPOSIT_CAP = 250_000e6;

    function run() external {
        address admin = vm.envAddress("ADMIN"); // proposes changes, 48 hours ahead, and keeps the fees at first. Should be a multisig
        address guardian = vm.envAddress("GUARDIAN"); // can stop new positions
        RateOracle oracle = RateOracle(vm.envAddress("ORACLE"));
        check(oracle);
        uint256 first = vm.envUint("ORACLE_DAY"); // day number of its first reading
        (, uint128 before) = oracle.midnight(Robinhood.USDG, first);
        (, uint128 next) = oracle.midnight(Robinhood.USDG, first + 1);
        uint256 today = block.timestamp / 1 days;
        bool right = first < today ? next != 0 : first == today && oracle.lastObservation(Robinhood.USDG).time >= today * 1 days;
        require(before == 0 && right, "wrong ORACLE_DAY");
        vm.startBroadcast();
        (ParityBook book, ParityOrders orders, ParityTimelock timelock) = deploy(oracle, admin, guardian);
        vm.stopBroadcast();

        string memory j = "d";
        string memory k = "USDG";
        vm.serializeAddress(k, "asset", address(book.asset()));
        vm.serializeAddress(k, "book", address(book));
        string memory list = vm.serializeString("m", k, vm.serializeAddress(k, "vault", address(book.vault())));
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeUint(j, "block", block.number);
        // Quotes need the midnight of seven days ago, and the first midnight on record is the one after the first reading.
        vm.serializeUint(j, "opens", (vm.envUint("ORACLE_DAY") + 8) * 1 days);
        vm.serializeAddress(j, "timelock", address(timelock));
        vm.serializeAddress(j, "pool", address(oracle.pool()));
        vm.serializeAddress(j, "morpho", address(Robinhood.MORPHO));
        vm.serializeBytes32(j, "marketId", Robinhood.MARKET);
        vm.serializeAddress(j, "oracle", address(oracle));
        vm.serializeAddress(j, "orders", address(orders));
        vm.serializeAddress(j, "renderer", address(book.renderer()));
        vm.writeJson(vm.serializeString(j, "markets", list), vm.envOr("OUT", string("./deployments/robinhood.json")));
    }

    /// @dev The oracle decides every payout and the pool holds all the money, and neither can ever be replaced. So the code of both
    ///      must be exactly the code in this repository. They have no owner, so with this code nobody can have put false readings
    ///      in the one or taken anything out of the other.
    function check(RateOracle oracle) public {
        address pool = address(oracle.pool());
        require(pool.codehash == address(new MorphoPool(Robinhood.MORPHO, Robinhood.MARKET)).codehash, "not our pool");
        require(address(oracle).codehash == address(new RateOracle(ILendingPool(pool), 24 hours, 7)).codehash, "not our oracle");
    }

    /// @dev Protocol fees go to `admin` until the token is there. See `DeployAuction`.
    function deploy(RateOracle oracle, address admin, address guardian)
        public
        returns (ParityBook book, ParityOrders orders, ParityTimelock timelock)
    {
        require(block.chainid == 4663, "Robinhood Chain only");
        require(oracle.window() == 24 hours && oracle.anchorDays() == 7, "wrong oracle");
        require(MorphoPool(address(oracle.pool())).marketId() == Robinhood.MARKET, "wrong market");
        require(oracle.count(Robinhood.USDG) != 0, "no readings yet");
        address receipt = address(oracle.pool());
        require(IERC20Metadata(Robinhood.USDG).decimals() == 6, "decimals");

        require(admin != address(0) && guardian != address(0), "missing address");

        timelock = new ParityTimelock(admin);
        book = new ParityBook(
            IERC20Metadata(Robinhood.USDG), IERC20(receipt), oracle, DEPOSIT_CAP, address(timelock), guardian, admin, new PositionRenderer(), Robinhood.settings()
        );
        ParityBook[] memory books = new ParityBook[](1);
        books[0] = book;
        orders = new ParityOrders(books);
    }
}

/// @notice Step three, once the token is launched: the auction that gives fees only to whoever burns the token for them. The admin then has
///         the timelock call `book.setFeeSink(auction)`, 48 hours ahead; `callData` is what it has to schedule, and then carry out.
contract DeployAuction is Script {
    function run() external returns (BurnAuction auction, bytes memory callData) {
        require(block.chainid == 4663, "Robinhood Chain only");
        IERC20Metadata token = IERC20Metadata(vm.envAddress("TOKEN"));
        vm.startBroadcast();
        (auction, callData) = deploy(token);
        vm.stopBroadcast();
    }

    function deploy(IERC20Metadata token) public returns (BurnAuction auction, bytes memory callData) {
        // The auction's prices, from 1,000 to a million to start with, are meant for about a billion tokens.
        require(token.decimals() == 18 && token.totalSupply() >= 100_000_000e18 && token.totalSupply() <= 10_000_000_000e18, "odd token");
        address[] memory fees = new address[](1);
        fees[0] = Robinhood.USDG;
        auction = new BurnAuction(token, 1_000_000e18, fees);
        callData = abi.encodeCall(ParityBook.setFeeSink, (address(auction)));
    }
}
