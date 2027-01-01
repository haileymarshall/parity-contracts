// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RealMorpho} from "../morpho/RealMorpho.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Robinhood} from "../../script/DeployMainnet.s.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";
import {Market} from "../../src/interfaces/IMorpho.sol";

/// @dev Findings of the sixth audit, on Morpho's own bytecode with the settings of the launch script.
contract SixthMorphoTest is RealMorpho {
    function setUp() public {
        deployMarket();
        oracle = new RateOracle(pool, 24 hours, 7);
        ParityBook.Params memory p = Robinhood.settings();
        p.maxDeposit = 250_000e6; // the harder case: the governor has raised it
        book = new ParityBook(
            IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 250_000e6, gov, guard, sink, IRenderer(new PositionRenderer()), p
        );
        vault = book.vault();
        oracle.poke(address(usd));
        address[3] memory who = [lp, alice, bob];
        for (uint256 i; i < 3; ++i) {
            fund(who[i], 50_000_000e6);
        }
        vm.startPrank(bob);
        usd.approve(address(MORPHO), type(uint256).max);
        coll.approve(address(MORPHO), type(uint256).max);
        vm.stopPrank();
        coll.mint(bob, 1_000_000e6);
        vm.prank(bob);
        MORPHO.supplyCollateral(mp, 1_000_000e6, bob, "");
    }

    function _hours(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        book.roll();
    }

    function _repayAll() internal {
        (, uint128 shares,) = MORPHO.position(id, borrower);
        vm.prank(borrower);
        MORPHO.repay(mp, 0, shares, borrower, "");
        assertEq(MORPHO.market(id).totalBorrowAssets, 0);
    }

    /// Borrow shares that round down to no money at all, which pushes the raw index down; then give them back for one unit.
    function _downAndUp(uint256 times) internal {
        vm.startPrank(bob);
        uint256 mine;
        for (uint256 i; i < times; ++i) {
            uint256 x = uint256(MORPHO.market(id).totalBorrowShares) + 1e6 - 1;
            (uint256 got,) = MORPHO.borrow(mp, 0, x, bob, bob);
            assertEq(got, 0);
            mine += x;
        }
        oracle.poke(address(usd));
        MORPHO.repay(mp, 0, mine, bob, "");
        vm.stopPrank();
        oracle.poke(address(usd));
    }

    // ------------------------------------------------------------------ 1 and 2

    function test_anEmptyMarketAddsNothing() public {
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        _hours(9 * 24);
        (uint256 a, ParityBook.Quote memory q) = openAs(alice, LOCK, 30 days, 400_000e6, 0);
        _hours(1);
        _repayAll();
        oracle.poke(address(usd));
        (, uint256 before) = oracle.current(address(usd));
        for (uint256 i; i < 31; ++i) {
            _downAndUp(1 + i % 16);
            _hours(24);
        }
        (, uint256 now_) = oracle.current(address(usd));
        assertEq(now_, before);
        assertLt(book.settle(a), q.cost / 20); // an hour of interest
    }

    function test_anEmptyMarketFreezesNothing() public {
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        _hours(9 * 24);
        (uint256 a,) = openAs(alice, LOCK, 30 days, 100_000e6, 0);
        _repayAll();
        _downAndUp(40); // a million million times down
        _hours(24 * 3);
        vm.prank(alice);
        book.close(a, 0);
        uint256 s = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(s);
        _hours(24);
        vm.prank(lp);
        assertGt(vault.claimWithdraw(s, 0), 249_000e6);
    }

    /// While the index waits to pass its old height a lock would pay nothing, so none is sold.
    function test_nothingOpensWhileTheIndexWaits() public {
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        _hours(9 * 24);
        _repayAll();
        skip(1);
        vm.prank(borrower);
        MORPHO.borrow(mp, 300_000_000e6, 0, borrower, borrower);
        skip(1);
        assertTrue(oracle.frozen(address(usd)));
        vm.prank(alice);
        vm.expectRevert(ParityBook.PoolFull.selector);
        book.open(LOCK, 30 days, 10_000e6, 0, 10e18, type(uint256).max, 0, alice);
        _hours(24 * 30);
        skip(1);
        assertFalse(oracle.frozen(address(usd)));
        openAs(alice, LOCK, 30 days, 10_000e6, 0);
    }

    /// Indexes that outgrow their slot stand still. Nothing wraps, nothing stops.
    function testFuzz_hugeIndexesStopNothing(uint256 s, uint256 b, uint256 s2, uint256 b2) public {
        _hours(30);
        uint256[4] memory x = [bound(s, 1, 1e38), bound(b, 1, 1e38), bound(s2, 1, 1e38), bound(b2, 1, 1e38)];
        for (uint256 i; i < 6; ++i) {
            vm.mockCall(address(pool), abi.encodeWithSelector(ILendingPool.getReserveNormalizedIncome.selector), abi.encode(x[(i % 2) * 2]));
            vm.mockCall(address(pool), abi.encodeWithSelector(ILendingPool.getReserveNormalizedVariableDebt.selector), abi.encode(x[(i % 2) * 2 + 1]));
            (uint256 a0, uint256 a1) = oracle.current(address(usd));
            skip(i % 3 == 2 ? 2 days : 9 hours);
            book.roll();
            oracle.poke(address(usd));
            (uint256 c0, uint256 c1) = oracle.current(address(usd));
            assertGe(c0, a0);
            assertGe(c1, a1);
            oracle.average(address(usd));
            book.liabilities();
        }
    }

    // ------------------------------------------------------------------ 3: the cap. Simple on purpose, see "Known and accepted"

    /// Asking back what came does not make room for more.
    function test_waitingMoneyStaysUnderTheCap() public {
        vm.startPrank(bob);
        vault.deposit(150_000e6, bob, 0);
        vault.requestWithdraw(vault.balanceOf(bob));
        vault.deposit(99_999e6, bob, 0);
        vault.requestWithdraw(vault.balanceOf(bob));
        vm.expectRevert(ParityVault.CapReached.selector);
        vault.deposit(10e6, bob, 0);
        vm.stopPrank();
        assertLe(vault.totalAssets(), 250_000e6);
        skip(1 days);
        uint256 all = vault.balanceOf(address(vault));
        vm.prank(bob);
        vault.claimWithdraw(all, 0);
        vm.prank(lp);
        vault.deposit(249_999e6, lp, 0); // leaving makes the room again
    }

    /// Interest carries a full vault above its cap. Staying after all still works, at any time.
    function test_stayingWorksInAFullVault() public {
        vm.startPrank(bob);
        vault.deposit(250_000e6, bob, 0);
        skip(2 days);
        uint256 s = vault.balanceOf(bob);
        vault.requestWithdraw(s / 250);
        vault.cancelWithdraw();
        vault.requestWithdraw(s / 250);
        skip(1 days);
        vault.cancelWithdraw();
        assertEq(vault.balanceOf(bob), s);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ 4: a large fixed deposit on little money

    function test_fixedDepositsStayBelowTwiceTheirBacking() public {
        vm.prank(lp);
        vault.deposit(30_000e6, lp, 0);
        _hours(9 * 24);
        skip(1);
        uint256 backing = vault.backing();
        vm.prank(alice);
        vm.expectRevert(ParityBook.MarketFull.selector);
        book.open(EARN, 7 days, 2 * backing + 1, 0, 0, type(uint256).max, 0, alice);
        openAs(alice, EARN, 7 days, 2 * backing - 10e6, 0);
        assertGt(vault.maxWithdrawable() * 100, vault.totalAssets() * 78);
    }

    // ------------------------------------------------------------------ 5: dust

    function test_dustStopsNoDeposit() public {
        _hours(1);
        vm.prank(bob);
        vault.deposit(1, bob, 0);
        assertEq(vault.totalAssets(), 0);
        vm.prank(lp);
        vault.deposit(100_000e6, lp, 0);
        assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(lp)), 100_000e6, 2);
    }
}
