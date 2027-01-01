// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Base} from "./Base.sol";
import {ParityBook} from "../src/ParityBook.sol";
import {ParityVault} from "../src/ParityVault.sol";
import {ParityOrders} from "../src/ParityOrders.sol";
import {ParityToken} from "../src/testnet/ParityToken.sol";
import {BurnAuction} from "../src/BurnAuction.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {RateMath} from "../src/libraries/RateMath.sol";
import {ILendingPool} from "../src/interfaces/ILendingPool.sol";

contract ParityTest is Base {
    function setUp() public {
        deployLocal();
    }

    function test_math_matchesReference() public pure {
        // ln 2, ln(1+e), ln(1+e^-3), ln(1+e^10)
        assertApproxEqAbs(RateMath.softplus(0), 693147180559945309, 1e6);
        assertApproxEqAbs(RateMath.softplus(1e18), 1313261687518222834, 1e6);
        assertApproxEqAbs(RateMath.softplus(-3e18), 48587351573742059, 1e6);
        assertApproxEqAbs(RateMath.softplus(10e18), 10000045398899216865, 1e6);
        // 4% yearly volatility over 90 days
        assertApproxEqAbs(RateMath.scale(0.04e18, 90 days), 6322600000000000, 5e12);
    }

    function testFuzz_math_callIsSane(uint256 f, uint256 k, uint256 s) public pure {
        f = bound(f, 0, 1e18);
        k = bound(k, 0, 1e18);
        s = bound(s, 1e12, 0.3e18);
        uint256 v = RateMath.callRate(int256(f), int256(k), s);
        assertGe(v, f > k ? f - k : 0);
        assertLe(v, (f > k ? f - k : 0) + s * 7 / 10);
        assertLe(RateMath.callRate(int256(f), int256(k + 1e15), s), v + 1e6);
    }

    function test_oracle_averageAndMidnight() public {
        (bool ready, uint256 s, uint256 b) = oracle.average(address(usd));
        assertTrue(ready);
        assertApproxEqRel(b, 0.05e18, 0.31e18);
        assertLt(s, b);
        uint256 day = block.timestamp / 1 days + 3;
        vm.warp(day * 1 days);
        (, uint256 exact) = oracle.current(address(usd));
        vm.warp(day * 1 days + 5 hours);
        oracle.poke(address(usd));
        (, uint128 kept) = oracle.midnight(address(usd), day);
        assertApproxEqRel(uint256(kept), exact, 0.0002e18);
    }

    function test_oracle_notReadyBlocksOpening() public {
        RateOracle fresh = new RateOracle(lender, 6 hours, 0);
        vm.expectRevert(RateOracle.NotReady.selector);
        fresh.band(address(usd));
    }

    function test_lock_makesTheLoanFixed() public {
        lpDeposit(1_000_000e6);
        uint256 n = 1_000_000e6;
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, LOCK, 90 days, n, 0);
        (, uint256 i0) = oracle.current(address(usd));
        vm.warp(q.maturity);
        (, uint256 i1) = oracle.current(address(usd));
        uint256 owedToMorpho = n * (i1 - i0) / i0;
        uint256 before = usd.balanceOf(alice);
        book.settle(id);
        uint256 got = usd.balanceOf(alice) - before;
        // The payout is Morpho's interest, so the borrower's whole cost is what they paid up front.
        assertApproxEqAbs(got, owedToMorpho, 2);
        uint256 t = q.maturity - book_start;
        assertApproxEqAbs(q.cost, n * q.rate * t / 1e18 / 365 days, 1);
    }

    uint256 book_start = 1_798_600_000 + 8 hours;

    function test_earn_paysExactlyTheFixedRate() public {
        lpDeposit(1_000_000e6);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, EARN, 180 days, 400_000e6, 0);
        assertGt(q.rate, 0);
        vm.warp(q.maturity + 3 days);
        uint256 before = usd.balanceOf(alice);
        book.settle(id);
        assertEq(usd.balanceOf(alice) - before, q.maxPayout);
        assertEq(q.maxPayout, 400_000e6 + 400_000e6 * (q.rate * (q.maturity - book_start)) / (1e18 * 365 days));
    }

    function test_cap_paysOnlyAboveTheStrike() public {
        lpDeposit(1_000_000e6);
        (uint256 hi, ParityBook.Quote memory qh) = openAs(alice, CAP, 30 days, 500_000e6, 0.15e18);
        (uint256 lo, ParityBook.Quote memory ql) = openAs(alice, CAP, 30 days, 500_000e6, 0.04e18);
        assertLt(qh.cost, ql.cost);
        vm.warp(ql.maturity);
        assertEq(book.settle(hi), 0);
        assertGt(book.settle(lo), 0);
    }

    function test_settlement_isFixedAtMaturityHoweverLate() public {
        lpDeposit(1_000_000e6);
        (uint256 a, ParityBook.Quote memory q) = openAs(alice, LOCK, 30 days, 100_000e6, 0);
        (uint256 b,) = openAs(bob, LOCK, 30 days, 100_000e6, 0);
        vm.warp(q.maturity);
        uint256 first = book.settle(a);
        vm.warp(q.maturity + 60 days);
        assertApproxEqAbs(book.settle(b), first, 1);
    }

    function testFuzz_openThenCloseNeverProfits(uint8 k, uint8 t, uint256 n, uint256 strike) public {
        lpDeposit(5_000_000e6);
        ParityBook.Kind kind = ParityBook.Kind(k % 3);
        uint256[4] memory terms = [uint256(7 days), 30 days, 90 days, 180 days];
        n = bound(n, 10e6, 1_000_000e6);
        strike = kind == CAP ? book.strikeAt(strike % 5) : 0;
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, kind, terms[t % 4], n, strike);
        vm.prank(alice);
        uint256 out = book.close(id, 0);
        assertLe(out, q.cost);
    }

    function test_spikingTheSpotRateOnlyHurtsTheTrader() public {
        lpDeposit(1_000_000e6);
        uint256 fair = book.quote(LOCK, 30 days, 100_000e6, 0).cost;
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentVariableBorrowRate = 0.15e27;
        d.currentLiquidityRate = 0.8e27;
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        assertGt(book.quote(LOCK, 30 days, 100_000e6, 0).cost, fair);
        (, , , uint256 hi) = oracle.band(address(usd));
        assertEq(hi, 0.15e18);
        // past the ceiling nothing is sold at all
        d.currentVariableBorrowRate = 0.9e27;
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        vm.expectRevert(ParityBook.NoRate.selector);
        book.quote(LOCK, 30 days, 100_000e6, 0);
        // pushing it to zero cannot make a lock cheaper, nor a deposit pay more
        d.currentVariableBorrowRate = 0;
        d.currentLiquidityRate = 0;
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        assertGe(book.quote(LOCK, 30 days, 100_000e6, 0).cost + 100_000e6 * 3 / 1000, fair);
    }

    function test_vaultNeverTakesMoreThanItCanPay() public {
        lpDeposit(10_000e6);
        vm.expectRevert(ParityBook.VaultFull.selector);
        vm.prank(alice);
        book.open(LOCK, 180 days, 1_000_000e6, 0, 10e18, type(uint256).max, 0, alice);
    }

    function test_vault_withdrawalWaitsADayAndRespectsReserves() public {
        lpDeposit(100_000e6);
        openAs(alice, LOCK, 180 days, 500_000e6, 0);
        uint256 shares = vault.balanceOf(lp);
        vm.startPrank(lp);
        vault.requestWithdraw(shares);
        vm.expectRevert(ParityVault.NotReadyYet.selector);
        vault.claimWithdraw(shares, 0);
        skip(1 days);
        vm.expectRevert(ParityVault.FundsReserved.selector);
        vault.claimWithdraw(shares, 0);
        uint256 out = vault.claimWithdraw(shares / 4, 0);
        assertGt(out, 24_000e6);
        vault.cancelWithdraw();
        vm.stopPrank();
        assertApproxEqAbs(vault.balanceOf(lp), shares * 3 / 4, 1);
    }

    function test_vault_firstDepositorCannotInflateShares() public {
        vm.startPrank(alice);
        vault.deposit(1, alice, 0);
        usd.transfer(address(vault), 1_000_000e6);
        vm.stopPrank();
        vm.prank(bob);
        uint256 s = vault.deposit(500_000e6, bob, 0);
        assertGt(vault.convertToAssets(s), 499_000e6);
    }

    function test_vault_paysInDepositTokenWhenMorphoHasNoCash() public {
        lpDeposit(100_000e6);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, EARN, 7 days, 10_000e6, 0);
        vm.warp(q.maturity);
        vm.mockCallRevert(address(lender), abi.encodeWithSelector(ILendingPool.withdraw.selector), "no cash");
        book.settle(id); // by someone else, so it waits for her
        assertEq(vault.owed(alice), q.maxPayout);
        vm.prank(alice);
        vault.payOwed(alice);
        assertApproxEqAbs(vault.receipt().balanceOf(alice), q.maxPayout, 2);
    }

    function test_onlyHolderClosesAndAnyoneSettles() public {
        lpDeposit(100_000e6);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, EARN, 7 days, 1_000e6, 0);
        vm.prank(bob);
        vm.expectRevert();
        book.close(id, 0);
        vm.expectRevert(ParityBook.NotMatured.selector);
        book.settle(id);
        vm.prank(alice);
        book.transferFrom(alice, bob, id);
        vm.warp(q.maturity);
        uint256 before = usd.balanceOf(bob);
        book.settle(id);
        assertEq(usd.balanceOf(bob) - before, q.maxPayout);
        vm.expectRevert();
        book.settle(id);
    }

    function test_guardianStopsOpeningButNeverLeaving() public {
        lpDeposit(100_000e6);
        (uint256 id,) = openAs(alice, EARN, 30 days, 1_000e6, 0);
        vm.prank(alice);
        vm.expectRevert(ParityBook.OnlyGovernor.selector);
        book.setPaused(true);
        vm.prank(guard);
        book.setPaused(true);
        vm.prank(alice);
        vm.expectRevert(ParityBook.Paused.selector);
        book.open(EARN, 30 days, 1_000e6, 0, 0, type(uint256).max, 0, alice);
        vm.prank(alice);
        assertGt(book.close(id, 0), 990e6);
        ParityBook.Params memory p = defaults();
        vm.prank(guard);
        vm.expectRevert(ParityBook.OnlyGovernor.selector);
        book.setParams(p);
        p.feeRate = 0.02e18;
        vm.prank(gov);
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        book.setParams(p);
    }

    function test_slippageGuards() public {
        lpDeposit(100_000e6);
        vm.startPrank(alice);
        vm.expectPartialRevert(ParityBook.RateMoved.selector);
        book.open(LOCK, 30 days, 1_000e6, 0, 0.001e18, type(uint256).max, 0, alice);
        vm.expectPartialRevert(ParityBook.RateMoved.selector);
        book.open(EARN, 30 days, 1_000e6, 0, 0.5e18, type(uint256).max, 0, alice);
        vm.expectPartialRevert(ParityBook.CostTooHigh.selector);
        book.open(LOCK, 30 days, 1_000e6, 0, 1e18, 1, 0, alice);
        vm.stopPrank();
    }

    function test_tokenURI() public {
        lpDeposit(100_000e6);
        (uint256 id,) = openAs(alice, LOCK, 30 days, 1_000e6, 0);
        assertGt(bytes(book.tokenURI(id)).length, 500);
    }

    // -------------------------------------------------------------- orders

    function _orders() internal returns (ParityOrders o) {
        ParityBook[] memory b = new ParityBook[](1);
        b[0] = book;
        o = new ParityOrders(b);
        vm.prank(alice);
        usd.approve(address(o), type(uint256).max);
    }

    function test_order_waitsForItsRate() public {
        ParityOrders o = _orders();
        lpDeposit(1_000_000e6);
        uint256 now_ = book.quote(LOCK, 30 days, 100_000e6, 0).rate;
        for (uint256 i; i < 40 && now_ < 0.065e18; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
            now_ = book.quote(LOCK, 30 days, 100_000e6, 0).rate;
        }
        vm.prank(alice);
        uint256 id = o.place(book, LOCK, 30 days, uint40(block.timestamp + 60 days), 100_000e6, 0, uint64(now_ * 85 / 100), 2_000e6, 1e6, 0);
        vm.expectPartialRevert(ParityBook.RateMoved.selector);
        o.fill(id);
        bool done;
        for (uint256 i; i < 60 && !done; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
            uint256 bobBefore = usd.balanceOf(bob);
            vm.prank(bob);
            try o.fill(id) returns (uint256 pid) {
                done = true;
                assertEq(book.ownerOf(pid), alice);
                assertLe(book.position(pid).rate, now_ * 85 / 100);
                assertEq(usd.balanceOf(bob) - bobBefore, 1e6);
                assertEq(usd.balanceOf(address(o)), 0);
            } catch {}
        }
        assertTrue(done);
        vm.expectRevert(ParityOrders.Gone.selector);
        o.fill(id);
    }

    function test_order_cancel() public {
        ParityOrders o = _orders();
        uint256 before = usd.balanceOf(alice);
        vm.prank(alice);
        uint256 id = o.place(book, EARN, 30 days, uint40(block.timestamp + 1 days), 100e6, 0, 0.9e18, 100e6, 1e6, 0);
        vm.prank(bob);
        vm.expectRevert(ParityOrders.NotMaker.selector);
        o.cancel(id);
        skip(2 days);
        vm.prank(bob);
        o.cancel(id);
        assertEq(usd.balanceOf(alice), before);
    }

    // -------------------------------------------------------------- token

    function test_burnAuction() public {
        ParityToken t = new ParityToken(alice);
        address[] memory fees = new address[](1);
        fees[0] = address(usd);
        BurnAuction a = new BurnAuction(IERC20(address(t)), 1_000_000e18, fees);
        usd.transfer(address(a), 500e6);
        address[] memory list = new address[](1);
        list[0] = address(usd);
        vm.startPrank(alice);
        t.approve(address(a), type(uint256).max);
        vm.expectPartialRevert(BurnAuction.TooExpensive.selector);
        a.buy(list, alice, 0, 1e18);
        skip(2 days + 12 hours);
        uint256 p = a.price();
        uint256 before = usd.balanceOf(alice);
        a.buy(list, alice, 0, p);
        assertEq(t.balanceOf(a.BURNED()), p);
        assertEq(usd.balanceOf(alice) - before, 500e6);
        assertEq(a.startPrice(), p * 2);
        vm.expectRevert(BurnAuction.EpochMoved.selector);
        a.buy(list, alice, 0, type(uint256).max);
        vm.stopPrank();
    }
}

contract PoolFullTest is Base {
    function setUp() public {
        deployLocal();
    }

    function test_noFixedDepositsWhileMorphoIsFull_andAnyoneCanInvestLater() public {
        vm.mockCallRevert(address(lender), abi.encodeWithSelector(ILendingPool.supply.selector), "cap");
        lpDeposit(100_000e6);
        assertEq(usd.balanceOf(address(vault)), 100_000e6);
        vm.prank(alice);
        vm.expectRevert(ParityBook.PoolFull.selector);
        book.open(EARN, 30 days, 1_000e6, 0, 0, type(uint256).max, 0, alice);
        openAs(alice, LOCK, 30 days, 10_000e6, 0);
        vm.clearMockedCalls();
        vault.invest();
        assertEq(usd.balanceOf(address(vault)), 0);
        openAs(alice, EARN, 30 days, 1_000e6, 0);
    }
}
