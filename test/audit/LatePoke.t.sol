// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";
import {TestPool, TestStable} from "../../src/testnet/TestPool.sol";

/// @dev Mainnet settings from script/DeployMainnet.s.sol (window 24h, anchor 7 days, deposit cap 250k) on the stand-in pool.
contract LatePokeProof is Test {
    TestPool lender;
    TestStable usd;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");
    address eve = makeAddr("eve");

    function setUp() public {
        vm.warp(1_798_600_000);
        lender = new TestPool();
        usd = new TestStable("Test USD", "tUSD", address(lender));
        address a = lender.list(address(usd), 0.034e18, 0.05e18, 0.3e18, 0);
        oracle = new RateOracle(lender, 24 hours, 7);
        oracle.poke(address(usd));
        for (uint256 i; i < 9 * 24; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        ParityBook.Params memory p = ParityBook.Params({
            width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18,
            maxEarn: 0.045e18, minBorrow: 0.06e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6
        });
        book = new ParityBook(
            IERC20Metadata(address(usd)), IERC20(a), oracle, 250_000e6, makeAddr("gov"), makeAddr("guard"), makeAddr("sink"),
            IRenderer(address(new PositionRenderer())), p
        );
        vault = book.vault();
        address[3] memory who = [lp, alice, eve];
        for (uint256 i; i < 3; ++i) {
            usd.mint(who[i], 10_000_000e6);
            vm.startPrank(who[i]);
            usd.approve(address(book), type(uint256).max);
            usd.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    uint256 sx;
    uint256 bx;

    /// Morpho at supply `s` and borrow `b` a year for `time`, with no reading taken.
    function _run(uint256 s, uint256 b, uint256 time) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        skip(time);
        sx += sx * s / 1e18 * time / 365 days;
        bx += bx * b / 1e18 * time / 365 days;
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(sx));
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(bx));
    }

    /// Money counts only once it has settled.
    function _settle() internal {
        for (uint256 i; i < 29; ++i) {
            skip(6 hours);
            book.roll();
        }
    }

    /// README: positions "settle on that midnight's index, whoever settles and however late". With no reading between
    /// three days before maturity and three days after, what Morpho charged after maturity is paid to the holder.
    function test_ratesAfterMaturityAreNotPaid() public {
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        _settle();
        (sx, bx) = oracle.current(address(usd));
        _run(0.034e18, 0.05e18, 1 hours);
        book.roll();
        vm.prank(alice);
        (uint256 id, ParityBook.Quote memory q) = book.open(ParityBook.Kind.LOCK, 7 days, 500_000e6, 0, 10e18, type(uint256).max, 0, alice);
        _run(0.034e18, 0.05e18, q.maturity - 3 days - block.timestamp);
        book.roll(); // last reading: three days before maturity
        _run(0.034e18, 0.05e18, 3 days); // 5% all the way to maturity
        uint256 snap = vm.snapshotState();
        uint256 atMidnight = book.settle(id); // settled at 00:00: what Morpho really charged
        vm.revertToState(snap);
        _run(0.2e18, 0.25e18, 3 days); // 25% for three days after maturity, nobody touches the market
        uint256 late = book.settle(id);
        emit log_named_uint("payout settled at maturity", atMidnight);
        emit log_named_uint("payout settled three days late", late);
        assertLe(late, atMidnight + atMidnight / 100, "holder is paid for rates after maturity");
    }
}
