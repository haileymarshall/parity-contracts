// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../src/ParityBook.sol";
import {ParityVault} from "../src/ParityVault.sol";
import {PositionRenderer} from "../src/PositionRenderer.sol";
import {TestPool, TestStable} from "../src/testnet/TestPool.sol";

abstract contract Base is Test {
    TestPool lender;
    TestStable usd;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address gov = makeAddr("gov");
    address guard = makeAddr("guard");
    address sink = makeAddr("sink");
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    ParityBook.Kind constant LOCK = ParityBook.Kind.LOCK;
    ParityBook.Kind constant EARN = ParityBook.Kind.EARN;
    ParityBook.Kind constant CAP = ParityBook.Kind.CAP;

    function defaults() internal pure returns (ParityBook.Params memory) {
        return ParityBook.Params({width: 0.03e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.04e18, ceiling: 0.25e18, maxUtil: 0.8e18, maxEarn: 0.08e18, minBorrow: 0.02e18, maxLock: 20_000_000e6, maxDeposit: 20_000_000e6, maxCap: 20_000_000e6});
    }

    function anchorDays() internal pure virtual returns (uint256) {
        return 0;
    }

    function deployLocal() internal virtual {
        vm.warp(1_798_600_000);
        lender = new TestPool();
        usd = new TestStable("Test USD", "tUSD", address(lender));
        address a = lender.list(address(usd), 0.034e18, 0.05e18, 0.3e18, 0);
        oracle = new RateOracle(lender, 6 hours, anchorDays());
        book = new ParityBook(IERC20Metadata(address(usd)), IERC20(a), oracle, 10_000_000e6, gov, guard, sink, IRenderer(new PositionRenderer()), defaults());
        vault = book.vault();
        oracle.poke(address(usd));
        for (uint256 i; i < 8; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        address[4] memory who = [lp, alice, bob, address(this)];
        for (uint256 i; i < 4; ++i) {
            fund(who[i], 50_000_000e6);
        }
    }

    function fund(address who, uint256 amount) internal {
        usd.mint(who, amount);
        vm.startPrank(who);
        usd.approve(address(book), type(uint256).max);
        usd.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function lpDeposit(uint256 amount) internal {
        vm.prank(lp);
        vault.deposit(amount, lp, 0);
        settleMoney();
    }

    /// New positions count on money only once it has been here for up to a week.
    function settleMoney() internal virtual {
        if (vault.settleTime() == 0) return;
        for (uint256 i; i < 7 * 4 + 1; ++i) {
            skip(6 hours);
            book.roll();
        }
    }

    function openAs(address who, ParityBook.Kind k, uint256 term, uint256 n, uint256 strike)
        internal
        virtual
        returns (uint256 id, ParityBook.Quote memory q)
    {
        vm.prank(who);
        (id, q) = book.open(k, term, n, strike, k == EARN ? 0 : 10e18, type(uint256).max, 0, who);
    }
}
