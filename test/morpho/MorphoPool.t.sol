// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RealMorpho} from "./RealMorpho.sol";
import {MorphoPool} from "../../src/MorphoPool.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";
import {Market} from "../../src/interfaces/IMorpho.sol";
import {ParityBook} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";

/// @dev The pool on its own.
contract MorphoPoolTest is RealMorpho {
    function setUp() public {
        deployMarket();
        address[2] memory who = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            usd.mint(who[i], 1_000_000_000e6);
            vm.prank(who[i]);
            usd.approve(address(pool), type(uint256).max);
        }
    }

    function put(address who, uint256 amount) internal {
        vm.prank(who);
        pool.supply(address(usd), amount, who, 0);
    }

    function take(address who, uint256 amount) internal returns (uint256) {
        vm.prank(who);
        return pool.withdraw(address(usd), amount, who);
    }

    function indexes() internal view returns (uint256 s, uint256 b) {
        return (pool.getReserveNormalizedIncome(address(usd)), pool.getReserveNormalizedVariableDebt(address(usd)));
    }

    /// What the pool says before Morpho counts interest is exactly what Morpho then counts, whatever the rate, time and fee.
    function testFuzz_sameSumsAsMorpho(uint256 dt, uint256 used, uint256 fee, uint256 dt2) public {
        MORPHO.setFeeRecipient(sink);
        fee = bound(fee, 0, 0.25e18);
        if (fee != 0) MORPHO.setFee(mp, fee);
        vm.prank(borrower);
        MORPHO.borrow(mp, bound(used, 1, 39_000_000e6), 0, borrower, borrower);
        put(alice, 1_000_000e6);
        for (uint256 i; i < 2; ++i) {
            skip(bound(i == 0 ? dt : dt2, 1, 200 days));
            (uint256 s, uint256 b) = indexes();
            uint256 worth = pool.balanceOf(alice);
            ILendingPool.ReserveData memory d = pool.getReserveData(address(usd));
            MORPHO.accrueInterest(mp);
            (uint256 s2, uint256 b2) = indexes();
            assertEq(s, s2);
            assertEq(b, b2);
            assertEq(worth, pool.balanceOf(alice));
            assertEq(d.liquidityIndex, s);
            assertEq(d.variableBorrowIndex, b);
        }
    }

    /// The index is what a real loan costs, and what a real deposit earns.
    function testFuzz_indexIsWhatPeoplePay(uint256 dt) public {
        dt = bound(dt, 1 hours, 180 days);
        coll.mint(bob, 2_000_000e6);
        vm.startPrank(bob);
        coll.approve(address(MORPHO), type(uint256).max);
        usd.approve(address(MORPHO), type(uint256).max);
        MORPHO.supplyCollateral(mp, 2_000_000e6, bob, "");
        MORPHO.borrow(mp, 1_000_000e6, 0, bob, bob);
        vm.stopPrank();
        put(alice, 1_000_000e6);
        (uint256 s, uint256 b) = indexes();
        skip(dt);
        (uint256 s2, uint256 b2) = indexes();
        (, uint128 shares,) = MORPHO.position(id, bob);
        vm.prank(bob);
        (uint256 paid,) = MORPHO.repay(mp, 0, shares, bob, "");
        assertApproxEqAbs(paid, 1_000_000e6 * b2 / b, 2);
        assertApproxEqAbs(take(alice, type(uint256).max), 1_000_000e6 * s2 / s, 2);
        assertEq(pool.balanceOf(alice), 0);
        assertEq(pool.totalShares(), 0);
    }

    /// Yearly rates agree with how fast the indexes grow.
    function test_ratesMatchGrowth() public {
        ILendingPool.ReserveData memory d = pool.getReserveData(address(usd));
        (uint256 s, uint256 b) = indexes();
        skip(1 hours);
        (uint256 s2, uint256 b2) = indexes();
        assertApproxEqRel((b2 - b) * 1e27 / b * 365 days / 1 hours, d.currentVariableBorrowRate, 0.001e18);
        assertApproxEqRel((s2 - s) * 1e27 / s * 365 days / 1 hours, d.currentLiquidityRate, 0.001e18);
        assertGt(d.currentVariableBorrowRate, 0.03e27);
        assertLt(d.currentVariableBorrowRate, 0.05e27);
        assertEq(d.configuration, 1 << 57); // used this very second
        assertEq(pool.getReserveData(address(usd)).configuration, 0);
    }

    /// Nobody gets more out than they put in, and nobody's money moves when others come and go.
    function testFuzz_separateMoney(uint256 a, uint256 b, uint256 c, uint256 dt) public {
        a = bound(a, 1, 30_000_000e6);
        b = bound(b, 1, 30_000_000e6);
        put(alice, a);
        put(bob, b);
        assertLe(pool.balanceOf(alice), a);
        assertGe(pool.balanceOf(alice) + 1, a);
        skip(bound(dt, 0, 100 days));
        uint256 worth = pool.balanceOf(bob);
        c = bound(c, 1, pool.balanceOf(alice) == 0 ? 1 : pool.balanceOf(alice));
        if (pool.balanceOf(alice) != 0) assertEq(take(alice, c), c);
        assertApproxEqAbs(pool.balanceOf(bob), worth, 1);
        uint256 more = pool.balanceOf(alice) + 2;
        vm.prank(alice);
        vm.expectRevert(); // NotEnough, or Morpho's own refusal when it is more than the pool holds in all
        pool.withdraw(address(usd), more, alice);
        (uint256 held,,) = MORPHO.position(id, address(pool));
        assertEq(held, pool.totalShares());
        assertEq(held, pool.sharesOf(alice) + pool.sharesOf(bob));
    }

    /// The whole balance that is shown can always be taken or passed on.
    function testFuzz_shownIsReal(uint256 a, uint256 dt, bool pass) public {
        put(alice, bound(a, 2, 30_000_000e6));
        skip(bound(dt, 0, 300 days));
        uint256 all = pool.balanceOf(alice);
        if (all == 0) return;
        if (pass) {
            vm.prank(alice);
            pool.transfer(bob, all);
            assertApproxEqAbs(pool.balanceOf(bob), all, 1);
        } else {
            take(alice, all);
        }
        assertLe(pool.balanceOf(alice), 1);
    }

    function test_transferLimits() public {
        put(alice, 100e6);
        vm.startPrank(alice);
        vm.expectRevert(MorphoPool.NotEnough.selector);
        pool.transfer(bob, 101e6);
        vm.expectRevert(MorphoPool.NoReceiver.selector);
        pool.transfer(address(0), 1e6);
        uint256 before = pool.sharesOf(alice);
        pool.transfer(alice, 50e6); // to oneself changes nothing
        assertEq(pool.sharesOf(alice), before);
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert(MorphoPool.NotEnough.selector);
        pool.withdraw(address(usd), 1e6, bob);
    }

    /// Without cash nothing comes out, and a receipt that was passed on pays once there is some.
    function test_noCash() public {
        put(alice, 5_000_000e6);
        drain();
        vm.prank(alice);
        vm.expectRevert();
        pool.withdraw(address(usd), 1e6, alice);
        vm.prank(alice);
        pool.transfer(bob, 1_000_000e6);
        skip(1 days);
        refill(10_000_000e6);
        uint256 before = usd.balanceOf(bob);
        assertGt(take(bob, type(uint256).max), 1_000_000e6);
        assertGt(usd.balanceOf(bob) - before, 1_000_000e6);
    }

    /// Borrowing or lending any amount moves no index within the same second.
    function test_flashChangesNoIndex() public {
        skip(3 days);
        (uint256 s, uint256 b) = indexes();
        drain();
        (uint256 s2, uint256 b2) = indexes();
        assertApproxEqRel(s2, s, 1e4);
        assertApproxEqRel(b2, b, 1e4);
        refill(200_000_000e6);
        (s2, b2) = indexes();
        assertApproxEqRel(s2, s, 1e4);
        assertApproxEqRel(b2, b, 1e4);
    }

    function test_onlyItsAsset() public {
        vm.expectRevert(MorphoPool.WrongAsset.selector);
        pool.supply(address(coll), 1e6, alice, 0);
        vm.expectRevert(MorphoPool.WrongAsset.selector);
        pool.withdraw(address(coll), 1e6, alice);
        vm.expectRevert(MorphoPool.WrongAsset.selector);
        pool.getReserveNormalizedIncome(address(coll));
        vm.expectRevert(MorphoPool.WrongAsset.selector);
        pool.getReserveNormalizedVariableDebt(address(coll));
        vm.expectRevert(MorphoPool.WrongAsset.selector);
        pool.getReserveData(address(coll));
        vm.expectRevert(MorphoPool.NoMarket.selector);
        new MorphoPool(MORPHO, bytes32(uint256(1)));
        vm.expectRevert(MorphoPool.NoReceiver.selector);
        pool.supply(address(usd), 1e6, address(0), 0);
        assertEq(pool.name(), "Parity tUSD in Morpho");
        assertEq(pool.symbol(), "mtUSD");
        assertEq(pool.decimals(), 6);
    }
}

/// @dev Everything together, on the real Morpho.
contract ParityOnMorphoTest is RealMorpho {
    function setUp() public {
        deployLocal();
        lpDeposit(2_000_000e6);
    }

    function _days(uint256 n) internal {
        for (uint256 i; i < n * 4; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
        }
    }

    /// A lock pays back what a loan of that size cost.
    function test_lockPaysWhatTheLoanCost() public {
        coll.mint(bob, 200_000e6);
        vm.startPrank(bob);
        coll.approve(address(MORPHO), type(uint256).max);
        usd.approve(address(MORPHO), type(uint256).max);
        MORPHO.supplyCollateral(mp, 200_000e6, bob, "");
        MORPHO.borrow(mp, 100_000e6, 0, bob, bob);
        vm.stopPrank();
        (uint256 lock, ParityBook.Quote memory q) = openAs(bob, LOCK, 30 days, 100_000e6, 0);
        _days(30);
        vm.warp(q.maturity);
        uint256 paid = book.settle(lock);
        (, uint128 shares,) = MORPHO.position(id, bob);
        vm.prank(bob);
        (uint256 owed,) = MORPHO.repay(mp, 0, shares, bob, "");
        assertGt(paid, 300e6);
        assertApproxEqAbs(paid, owed - 100_000e6, 150); // the loan is a second older
    }

    function test_allThreeAndOut() public {
        (uint256 a,) = openAs(alice, LOCK, 30 days, 500_000e6, 0);
        (uint256 b, ParityBook.Quote memory q) = openAs(alice, EARN, 30 days, 100_000e6, 0);
        (uint256 c,) = openAs(alice, CAP, 30 days, 500_000e6, 0.04e18);
        assertEq(usd.balanceOf(address(vault)), 0);
        _days(31);
        book.settle(a);
        assertEq(book.settle(b), q.maxPayout);
        book.settle(c);
        assertEq(book.reserved(), 0);
        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(shares);
        skip(1 days);
        vm.prank(lp);
        assertGt(vault.claimWithdraw(shares, 0), 2_000_000e6);
        assertLe(vault.grossAssets(), 5);
    }

    /// All cash is lent out: closing, settling and leaving still work, paid with receipts that turn into money later.
    function test_noCashStopsNobody() public {
        (uint256 a,) = openAs(alice, LOCK, 7 days, 500_000e6, 0);
        (uint256 b,) = openAs(bob, EARN, 30 days, 100_000e6, 0);
        uint256 shares = vault.balanceOf(lp) / 4;
        vm.prank(lp);
        vault.requestWithdraw(shares);
        drain();
        skip(1 days);
        vm.prank(lp);
        uint256 out = vault.claimWithdraw(shares, 0);
        assertApproxEqAbs(pool.balanceOf(lp), out, 2);
        vm.prank(bob);
        uint256 got = book.close(b, 0);
        assertEq(vault.owed(bob), got);
        vm.prank(bob);
        vault.payOwed(bob);
        assertApproxEqAbs(pool.balanceOf(bob), got, 2);
        _days(8);
        uint256 due = book.settleValue(a);
        book.settle(a);
        vm.prank(alice);
        vault.payOwed(alice);
        assertApproxEqAbs(pool.balanceOf(alice), due, 2);
        assertEq(vault.totalOwed(), vault.owed(sink));
        refill(20_000_000e6);
        uint256 before = usd.balanceOf(lp);
        vm.prank(lp);
        pool.withdraw(address(usd), type(uint256).max, lp);
        assertGt(usd.balanceOf(lp) - before, out);
    }

    /// Morpho writes off a loan: deposits are worth less from that second, and still nothing is stuck.
    function test_writeOffStopsNobody() public {
        coll.mint(bob, 3_000_000e6);
        vm.startPrank(bob);
        coll.approve(address(MORPHO), type(uint256).max);
        usd.approve(address(MORPHO), type(uint256).max);
        MORPHO.supplyCollateral(mp, 3_000_000e6, bob, "");
        MORPHO.borrow(mp, 2_700_000e6, 0, bob, bob);
        vm.stopPrank();
        (uint256 a,) = openAs(alice, LOCK, 30 days, 500_000e6, 0);
        (uint256 b,) = openAs(alice, EARN, 30 days, 100_000e6, 0);
        (uint256 c,) = openAs(alice, CAP, 90 days, 100_000e6, 0.04e18);
        oracle.poke(address(usd));
        uint256 worth = vault.grossAssets();
        uint256 income = pool.getReserveNormalizedIncome(address(usd));
        price.set(0.1e36); // the collateral loses nine tenths of its price
        vm.prank(keeper);
        MORPHO.liquidate(mp, bob, 3_000_000e6, 0, "");
        price.set(1e36);
        assertLt(pool.getReserveNormalizedIncome(address(usd)), income);
        assertLt(vault.grossAssets(), worth - 5_000e6);
        for (uint256 i; i < 4; ++i) {
            skip(i == 0 ? 1 : 1 days);
            oracle.poke(address(usd));
            book.roll();
            oracle.band(address(usd));
        }
        vm.startPrank(alice);
        book.close(b, 0);
        book.close(c, 0);
        vm.stopPrank();
        uint256 shares = vault.balanceOf(lp) / 4;
        vm.prank(lp);
        vault.requestWithdraw(shares);
        skip(1 days);
        vm.prank(lp);
        vault.claimWithdraw(shares, 0);
        _days(30);
        assertGt(book.settle(a), 0);
        assertEq(book.reserved(), 0);
    }

    /// Paying back share by share takes a hair off the borrow index each time. That must stop nothing.
    function test_roundingStopsNothing() public {
        oracle.poke(address(usd));
        for (uint256 i; i < 300; ++i) {
            vm.prank(borrower);
            MORPHO.repay(mp, 0, 1, borrower, "");
        }
        (uint256 s, uint256 b) = oracle.current(address(usd));
        assertGe(b, oracle.lastObservation(address(usd)).borrowIndex);
        assertGe(s, oracle.lastObservation(address(usd)).supplyIndex);
        skip(1);
        book.roll();
        openAs(alice, LOCK, 7 days, 10_000e6, 0);
    }

    /// The whole market is paid back. Shares start again from nothing, and nothing gets stuck.
    function test_allLoansPaidBack() public {
        (uint256 a, ParityBook.Quote memory q) = openAs(alice, LOCK, 30 days, 100_000e6, 0);
        _days(10);
        (, uint128 shares,) = MORPHO.position(id, borrower);
        vm.prank(borrower);
        MORPHO.repay(mp, 0, shares, borrower, "");
        Market memory m = MORPHO.market(id);
        assertEq(m.totalBorrowAssets, 0);
        _days(25);
        uint256 paid = book.settle(a);
        assertGt(paid, 0);
        assertLt(paid, q.maxPayout);
        vm.expectRevert(ParityBook.NoRate.selector);
        book.quote(EARN, 30 days, 1_000e6, 0);
    }

    /// A push of the rate for one second or one hour does not make a position cheaper or a close richer.
    function test_pushPaysNothing() public {
        (uint256 a,) = openAs(alice, LOCK, 30 days, 100_000e6, 0);
        _days(3);
        uint256 value = book.closeValue(a);
        uint256 rate = book.quote(LOCK, 30 days, 100_000e6, 0).rate;
        uint256 earn = book.quote(EARN, 30 days, 10_000e6, 0).rate;
        drain();
        assertLe(book.closeValue(a), value);
        assertGt(book.quote(LOCK, 30 days, 100_000e6, 0).rate, rate);
        refill(200_000_000e6); // and far down
        assertLe(book.closeValue(a), value);
        assertGe(book.quote(LOCK, 30 days, 100_000e6, 0).rate + 0.0001e18, rate); // the average takes over from the rate now
        drain();
        assertLe(book.quote(EARN, 30 days, 10_000e6, 0).rate, earn + 0.0001e18);
    }
}
