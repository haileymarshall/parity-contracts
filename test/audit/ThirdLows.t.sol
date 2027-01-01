// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {ParityOrders} from "../../src/ParityOrders.sol";
import {ParityTimelock} from "../../src/ParityTimelock.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";
import {TestPool, TestStable} from "../../src/testnet/TestPool.sol";

/// Findings 3 to 12 of the third outside audit, with the mainnet settings and rates set by hand.
contract AuditThirdLowsTest is Test {
    TestPool lender;
    TestStable usd;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    PositionRenderer renderer;
    address aTok;
    address gov = makeAddr("gov");
    address guard = makeAddr("guard");
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");
    address carol = makeAddr("carol");
    address eve = makeAddr("eve");
    uint256 sx;
    uint256 bx;
    uint256 constant MAX = type(uint256).max;
    uint256 constant S = 0.033e18;
    uint256 constant B = 0.063e18;
    ParityBook.Kind constant LOCK = ParityBook.Kind.LOCK;
    ParityBook.Kind constant EARN = ParityBook.Kind.EARN;
    ParityBook.Kind constant CAP = ParityBook.Kind.CAP;

    function setUp() public {
        vm.warp(1_798_600_000);
        lender = new TestPool();
        usd = new TestStable("Test USD", "tUSD", address(lender));
        aTok = lender.list(address(usd), uint64(S), uint64(B), 0, 0);
        oracle = new RateOracle(lender, 24 hours, 7);
        renderer = new PositionRenderer();
        book = make(gov);
        vault = book.vault();
        address[4] memory who = [lp, alice, carol, eve];
        for (uint256 i; i < 4; ++i) {
            usd.mint(who[i], 10_000_000e6);
            vm.startPrank(who[i]);
            usd.approve(address(book), MAX);
            usd.approve(address(vault), MAX);
            vm.stopPrank();
        }
        oracle.poke(address(usd));
        (sx, bx) = oracle.current(address(usd));
        hold(S, B, 9 days, 6 hours);
    }

    function settings() internal pure returns (ParityBook.Params memory) {
        return ParityBook.Params({width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18, maxEarn: 0.045e18, minBorrow: 0.06e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6});
    }

    function make(address g) internal returns (ParityBook) {
        return new ParityBook(IERC20Metadata(address(usd)), IERC20(aTok), oracle, 250_000e6, g, guard, makeAddr("sink"), IRenderer(renderer), settings());
    }

    function spot(uint256 s, uint256 b) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
    }

    /// Hold rates for a while, rolling the book every `every` seconds (0: nobody calls anything).
    function hold(uint256 s, uint256 b, uint256 time, uint256 every) internal {
        spot(s, b);
        for (uint256 done; done < time;) {
            uint256 step = every == 0 || time - done < every ? time - done : every;
            skip(step);
            done += step;
            sx += sx * s / 1e18 * step / 365 days;
            bx += bx * b / 1e18 * step / 365 days;
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(sx));
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(bx));
            if (every != 0) book.roll();
        }
    }

    function dep(address who, uint256 a) internal returns (uint256 shares) {
        vm.prank(who);
        shares = vault.deposit(a, who, 0);
    }

    function op(address who, ParityBook.Kind k, uint256 term, uint256 n, uint256 strike) internal returns (uint256 id, ParityBook.Quote memory q) {
        vm.prank(who);
        (id, q) = book.open(k, term, n, strike, k == EARN ? 0 : 10e18, MAX, 0, who);
    }

    function ask(address who, uint256 shares) internal {
        vm.prank(who);
        vault.requestWithdraw(shares);
    }

    function claim(address who, uint256 shares) internal returns (uint256 got) {
        vm.prank(who);
        got = vault.claimWithdraw(shares, 0);
    }

    // 3: half a year of ended days, with something ending on each, can be worked through in parts.
    function test_3_aLongSilenceIsCaughtUpInParts() public {
        dep(lp, 250_000e6);
        hold(S, B, 9 days, 6 hours);
        uint256 last;
        for (uint256 i; i < 181; ++i) {
            (last,) = op(alice, LOCK, 180 days, 10e6, 0);
            hold(S, B, 1 days, 1 days);
        }
        hold(S, B, 181 days, 0);
        oracle.poke(address(usd));
        uint256 snap = vm.snapshotState();
        book.roll();
        uint256 whole = book.settle(last);
        uint256 frozen = book.frozenTotal();
        vm.revertToState(snap);
        uint256 owed = book.liabilities();
        while (book.lastDay() < vm.getBlockTimestamp() / 1 days) {
            vm.cool(address(book));
            vm.cool(address(oracle));
            uint256 gas = gasleft();
            book.rollTo(book.lastDay() + 50);
            assertLt(gas - gasleft(), 9_000_000);
            assertEq(book.liabilities(), owed); // a part done changes nothing that anyone can see
        }
        assertEq(book.settle(last), whole);
        assertEq(book.frozenTotal(), frozen);
    }

    // 4: money that is waiting to leave does not lower the price of risk that others will carry.
    function test_4_moneyWaitingToLeaveSetsNoPrice() public {
        dep(lp, 100_000e6);
        uint256 s = dep(eve, 149_000e6);
        hold(S, B, 9 days, 6 hours);
        uint256 snap = vm.snapshotState();
        ask(eve, s);
        uint256 waiting = book.quote(LOCK, 180 days, 400_000e6, 0).cost;
        vm.revertToState(snap); // this does not take back mocked rates, so the part that moves them comes last
        ask(eve, s);
        hold(S, B, 1 days, 6 hours);
        claim(eve, s);
        uint256 alone = book.quote(LOCK, 180 days, 400_000e6, 0).cost;
        assertGe(waiting, alone * 99 / 100);
    }

    // 5: a deposit made this second does not stand in for money that is waiting to leave.
    function test_5_newMoneyDoesNotReplaceLeavingMoney() public {
        dep(lp, 60_000e6);
        uint256 s = dep(carol, 100_000e6);
        hold(S, B, 8 days, 6 hours);
        ask(carol, s);
        hold(S, B, 1 days, 6 hours);
        uint256 before = vault.backing();
        dep(eve, 85_000e6);
        assertApproxEqAbs(vault.backing(), before, 2);
        vm.prank(eve);
        vm.expectRevert(ParityBook.VaultFull.selector);
        book.open(LOCK, 180 days, 400_000e6, 0, 10e18, MAX, 0, eve);
        claim(carol, s);
        assertApproxEqAbs(vault.backing(), before, 2);
    }

    // 6: closing never pays for growth the ceiling leaves no room for.
    function test_6_closingPaysNothingAboveTheCeiling() public {
        dep(lp, 250_000e6);
        hold(S, B, 9 days, 6 hours);
        hold(0.1e18, 0.22e18, 9 days, 6 hours);
        (uint256 id,) = op(alice, LOCK, 180 days, 500_000e6, 0);
        hold(S, B, 120 days, 6 hours);
        hold(0.1e18, 0.22e18, 9 days, 6 hours);
        ParityBook.Position memory p = book.position(id);
        uint256 value = book.closeValue(id);
        uint256 total = vault.totalAssets();
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        book.close(id, 0);
        assertGe(vault.totalAssets() + 5, total);
        vm.revertToState(snap);
        hold(0.5e18, 1e18, p.maturity - vm.getBlockTimestamp(), 6 hours); // the most it can ever pay
        assertLe(value, book.settleValue(id) + 100e6); // today's unused allowance, 0.055% of the notional at most
    }

    // 7: whoever fills an order cannot pick a rate for its maker.
    function test_7_aFillerCannotPushTheRate() public {
        dep(lp, 240_000e6);
        hold(S, B, 9 days, 6 hours);
        ParityBook[] memory books = new ParityBook[](1);
        books[0] = book;
        ParityOrders orders = new ParityOrders(books);
        vm.startPrank(alice);
        usd.approve(address(orders), MAX);
        uint256 a = orders.place(book, EARN, 180 days, uint40(block.timestamp + 30 days), 250_000e6, 0, 0.01e18, 250_000e6, 10e6, 0);
        uint256 b = orders.place(book, LOCK, 180 days, uint40(block.timestamp + 30 days), 1_000e6, 0, 1e18, 1_000e6, 10e6, 0);
        vm.stopPrank();
        uint256 honest = book.quote(EARN, 180 days, 250_000e6, 0).rate;
        spot(S * 7 / 10, B);
        vm.expectRevert(ParityOrders.RatePushed.selector);
        orders.fill(a);
        spot(S, B * 13 / 10);
        vm.expectRevert(ParityOrders.RatePushed.selector);
        orders.fill(b);
        spot(S * 96 / 100, B);
        uint256 id = orders.fill(a);
        assertGe(book.position(id).rate, honest - 0.0017e18);
        orders.fill(b);
    }

    // 8: a position whose result is fixed no longer counts as risk, settled or not.
    function test_8_anEndedPositionIsNoRisk() public {
        dep(lp, 200_000e6);
        hold(S, B, 9 days, 6 hours);
        (uint256 id,) = op(alice, CAP, 180 days, 500_000e6, 0.15e18);
        assertGt(book.atRisk(), 10_000e6);
        hold(S, B, 182 days, 1 days);
        assertEq(book.settleValue(id), 0);
        assertEq(book.atRisk(), 0);
        assertEq(book.endedReserved(), book.reserved());
        uint256 cost = book.quote(LOCK, 180 days, 300_000e6, 0).cost;
        book.settle(id);
        assertEq(book.endedReserved(), 0);
        assertApproxEqAbs(book.quote(LOCK, 180 days, 300_000e6, 0).cost, cost, 2);
        assertEq(vault.maxWithdrawable(), vault.totalAssets());
    }

    // 9 and 12: an announced change goes stale, and the wait can never be made endless.
    function test_9_anOldUnpauseCannotLiftANewPause() public {
        ParityTimelock t = new ParityTimelock(gov);
        ParityBook b = make(address(t));
        bytes memory data = abi.encodeCall(ParityBook.setPaused, (false));
        vm.prank(gov);
        t.schedule(address(b), 0, data, 0, 0, 48 hours);
        skip(48 hours + 3 days + 1);
        vm.prank(guard);
        b.setPaused(true);
        vm.expectRevert();
        t.execute(address(b), 0, data, 0, 0);
        vm.prank(gov);
        t.schedule(address(b), 0, data, 0, 0, 48 hours); // the same call can be announced again
        skip(48 hours);
        t.execute(address(b), 0, data, 0, 0);
        assertFalse(b.paused());
        vm.expectRevert();
        t.execute(address(b), 0, data, 0, 0);
    }

    function test_12_theWaitCannotBeMadeEndless() public {
        ParityTimelock t = new ParityTimelock(gov);
        bytes memory data = abi.encodeCall(t.updateDelay, (MAX));
        vm.prank(gov);
        t.schedule(address(t), 0, data, 0, 0, 48 hours);
        skip(48 hours);
        t.execute(address(t), 0, data, 0, 0);
        assertEq(t.getMinDelay(), 30 days);
        vm.prank(gov);
        t.schedule(address(book), 0, "", 0, 0, 30 days);
    }

    function test_12_sizesHaveALimit() public {
        ParityBook.Params memory p = settings();
        p.maxLock = 1_000_000e6;
        vm.prank(gov);
        book.setParams(p);
        p.maxCap = 1_000_004e6;
        vm.prank(gov);
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        book.setParams(p);
    }

    // 10: what anyone reads between a midnight and the next call is what that call will use.
    function test_10_viewsAreRightBeforeTheNextRoll() public {
        dep(lp, 250_000e6);
        hold(S, B, 9 days, 6 hours);
        op(alice, EARN, 7 days, 100_000e6, 0);
        op(alice, LOCK, 7 days, 200_000e6, 0);
        op(alice, CAP, 7 days, 200_000e6, 0.04e18);
        op(alice, CAP, 30 days, 100_000e6, 0.06e18);
        hold(S, B, 13 days, 0);
        uint256[5] memory a = [book.liabilities(), book.atRisk(), vault.totalAssets(), vault.maxWithdrawable(), book.meterNow()];
        uint256 cost = book.quote(LOCK, 30 days, 10_000e6, 0).cost;
        book.roll();
        uint256[5] memory b = [book.liabilities(), book.atRisk(), vault.totalAssets(), vault.maxWithdrawable(), book.meterNow()];
        for (uint256 i; i < 5; ++i) {
            assertEq(a[i], b[i]);
        }
        assertEq(book.quote(LOCK, 30 days, 10_000e6, 0).cost, cost);
    }

    // 11: after a quiet spell a holder can still see what closing pays.
    function test_11_previewWorksAfterAQuietWeek() public {
        dep(lp, 100_000e6);
        hold(S, B, 9 days, 6 hours);
        (uint256 id, ParityBook.Quote memory q) = op(alice, LOCK, 30 days, 100_000e6, 0);
        hold(S, B, q.maturity - vm.getBlockTimestamp() - 1 hours, 0);
        uint256 value = book.closeValue(id);
        (uint256[] memory ids,, uint256[] memory values) = renderer.positionsOf(book, alice, 0, 100);
        assertEq(ids.length, 1);
        assertEq(values[0], value);
        vm.prank(alice);
        assertEq(book.close(id, 0), value);
        assertGt(value, 500e6);
    }

    /// Days nobody recorded take nothing from a holder: growth in between counts as if it came evenly.
    function testFuzz_silenceCostsAHolderNothing(uint256 b1, uint256 b2, bool parts) public {
        (b1, b2) = (bound(b1, 0.02e18, 0.18e18), bound(b2, 0.02e18, 0.18e18));
        dep(lp, 250_000e6);
        hold(S, B, 9 days, 6 hours);
        (uint256 id, ParityBook.Quote memory q) = op(alice, LOCK, 90 days, 100_000e6, 0);
        uint256 from = bx;
        hold(S, b1, 40 days, 0);
        if (parts) book.roll();
        hold(S, b2, q.maturity - vm.getBlockTimestamp(), 0);
        assertApproxEqAbs(book.settleValue(id), 100_000e6 * (bx - from) / from, 60e6); // today's allowance at most
        book.settle(id);
    }

    /// With the same rates and the same readings, nobody can change a payout by choosing when to roll.
    function testFuzz_rollTimingChangesNothing(uint256 seed) public {
        dep(lp, 250_000e6);
        hold(S, B, 9 days, 6 hours);
        (uint256 a, ParityBook.Quote memory q) = op(alice, LOCK, 30 days, 200_000e6, 0);
        (uint256 b,) = op(alice, CAP, 30 days, 200_000e6, 0.08e18);
        uint256 snap = vm.snapshotState();
        (uint256 s0, uint256 b0) = (sx, bx);
        uint256[4] memory got;
        for (uint256 run; run < 2; ++run) {
            (sx, bx) = (s0, b0);
            for (uint256 i; vm.getBlockTimestamp() < q.maturity + 2 days; ++i) {
                uint256 r = uint256(keccak256(abi.encode(seed, i / 6)));
                hold(S, r % 4 == 0 ? (r >> 8) % 1.5e18 : (r >> 8) % 0.15e18, 5 hours, 0);
                if (run == 0 || (r >> (100 + i % 6)) & 1 == 0) oracle.poke(address(usd));
                else book.roll();
            }
            (got[run * 2], got[run * 2 + 1]) = (book.settle(a), book.settle(b));
            if (run == 0) vm.revertToState(snap);
        }
        assertEq(got[0], got[2]);
        assertEq(got[1], got[3]);
    }

    /// Whoever leaves with money that had settled takes exactly their part of a gain still to come; nobody else's changes.
    function testFuzz_leavingTakesOnesOwnPartOfAGain(uint256 a, uint256 c, uint256 wait) public {
        a = bound(a, 1_000e6, 120_000e6);
        c = bound(c, 1_000e6, 120_000e6);
        wait = bound(wait, 0, 1.9 days);
        uint256 sa = dep(lp, a);
        uint256 sc = dep(carol, c);
        hold(S, B, 9 days, 6 hours);
        (uint256 id,) = op(alice, EARN, 180 days, 50_000e6 < (a + c) / 2 ? 50_000e6 : (a + c) / 2, 0);
        ask(lp, sa);
        hold(S, B, 1 days + wait, 6 hours);
        vm.prank(alice);
        book.close(id, 0);
        dep(eve, 5_000e6); // comes and goes for nothing
        uint256 gain = vault.pendingGain();
        uint256 all = vault.totalSupply();
        uint256 other = vault.convertToAssets(sc) + gain * sc / all;
        uint256 due = vault.convertToAssets(sa) + gain * sa / all;
        assertApproxEqAbs(claim(lp, sa), due, 3);
        assertApproxEqAbs(vault.convertToAssets(sc) + vault.pendingGain() * sc / vault.totalSupply(), other, 5);
        uint256 se = vault.balanceOf(eve);
        ask(eve, se);
        hold(0, B, 1 days, 6 hours);
        assertLe(claim(eve, se), 5_000e6 + 3);
    }

    /// Shares keep their age when they change hands, and the total always matches.
    function testFuzz_ageTravelsWithShares(uint256 seed) public {
        address[3] memory who = [lp, carol, eve];
        for (uint256 i; i < 40; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            address w = who[r % 3];
            uint256 have = vault.balanceOf(w);
            uint256 part = have == 0 ? 0 : (r >> 32) % have + 1;
            uint256 act = (r >> 8) % 6;
            vm.startPrank(w);
            if (act == 0) try vault.deposit((r >> 64) % 40_000e6 + 1e6, w, 0) {} catch {}
            else if (act == 1 && have != 0) vault.requestWithdraw(part);
            else if (act == 2) try vault.cancelWithdraw() {} catch {}
            else if (act == 3 && have != 0) vault.transfer(who[(r >> 16) % 3], part);
            else if (act == 4) {
                (uint128 n,,) = vault.requests(w);
                if (n != 0) try vault.claimWithdraw((r >> 96) % n + 1, 0) {} catch {}
            }
            vm.stopPrank();
            hold(S, B, (r >> 128) % 3 days + 1, 0);
            vault.backing(); // never underflows
            assertLe(vault.backing(), vault.totalAssets());
        }
        hold(S, B, 1 days, 0);
        for (uint256 i; i < 3; ++i) {
            vm.startPrank(who[i]);
            (uint128 n,,) = vault.requests(who[i]);
            if (n != 0) try vault.cancelWithdraw() {} catch {} // others may have taken the place
            vm.stopPrank();
        }
        hold(S, B, 7 days, 0);
        assertApproxEqAbs(vault.backing(), vault.convertToAssets(vault.totalSupply() - vault.balanceOf(address(vault))), 1);
    }
}
