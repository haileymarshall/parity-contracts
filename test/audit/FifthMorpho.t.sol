// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RealMorpho, IMorphoFull} from "../morpho/RealMorpho.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Robinhood} from "../../script/DeployMainnet.s.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {ParityTimelock} from "../../src/ParityTimelock.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";
import {MarketParams, Market} from "../../src/interfaces/IMorpho.sol";

interface IFlash {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

/// @dev Findings of the fifth audit, on Morpho's own bytecode with the settings of the launch script.
contract FifthMorphoTest is RealMorpho {
    bytes inside; // what to do to the book while Morpho's cash is out
    bool lendBack; // supply the loan to the market first, which pushes the rate down
    bool worked;
    bytes answer;

    function setUp() public {
        deployMarket();
        oracle = new RateOracle(pool, 24 hours, 7);
        book = new ParityBook(
            IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 250_000e6, gov, guard, sink, IRenderer(new PositionRenderer()), Robinhood.settings()
        );
        vault = book.vault();
        oracle.poke(address(usd));
        address[4] memory who = [lp, alice, bob, address(this)];
        for (uint256 i; i < 4; ++i) {
            fund(who[i], 50_000_000e6);
        }
        usd.approve(address(MORPHO), type(uint256).max);
        vm.prank(lp);
        vault.deposit(125_000e6, lp, 0);
        vm.prank(bob);
        vault.deposit(125_000e6, bob, 0);
        _hours(9 * 24);
    }

    function _hours(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        book.roll();
    }

    function _flash(bool back, bytes memory call_) internal {
        (lendBack, inside) = (back, call_);
        IFlash(address(MORPHO)).flashLoan(address(usd), idle(), "");
    }

    function onMorphoFlashLoan(uint256 amount, bytes calldata) external {
        if (lendBack) MORPHO.supply(mp, amount, 0, address(this), "");
        (worked, answer) = address(book).call(inside);
        // What the book paid out in between is missing in Morpho, so a little of the loan is paid back from elsewhere.
        if (lendBack) MORPHO.withdraw(mp, amount - (worked ? 1_000_000e6 : 1), 0, address(this), address(this));
    }

    /// A loan of `size` loses nearly all of its collateral's worth and is written off.
    function _badLoan(uint256 size) internal returns (address who) {
        who = makeAddr("bad borrower");
        coll.mint(who, size * 11 / 10);
        vm.startPrank(who);
        coll.approve(address(MORPHO), type(uint256).max);
        MORPHO.supplyCollateral(mp, size * 11 / 10, who, "");
        MORPHO.borrow(mp, size, 0, who, who);
        vm.stopPrank();
    }

    function _writeOff(address who) internal {
        (,, uint128 c) = MORPHO.position(id, who);
        price.set(0.02e36);
        vm.prank(keeper);
        MORPHO.liquidate(mp, who, c, 0, "");
        price.set(1e36);
    }

    // ------------------------------------------------------------------ 1 and 6: a loss larger than depositors' money

    function test_lossLargerThanDepositors() public {
        (uint256 a, ParityBook.Quote memory q) = openAs(alice, EARN, 30 days, 250_000e6, 0);
        _writeOff(borrower);
        uint256 left = vault.grossAssets();
        assertLt(left, q.maxPayout);
        _hours(31 * 24);
        left = vault.grossAssets();
        uint256 had = usd.balanceOf(alice);
        book.settle(a);
        uint256 got = usd.balanceOf(alice) - had;
        assertApproxEqAbs(got, left, 2); // all there is, and the rest stays owed
        assertApproxEqAbs(got + vault.owed(alice), q.maxPayout, 2);

        // Depositors leave with nothing. A newcomer must still be refused while old debts would take their money.
        address[2] memory who = [lp, bob];
        for (uint256 i; i < 2; ++i) {
            uint256 s = vault.balanceOf(who[i]);
            vm.prank(who[i]);
            vault.requestWithdraw(s);
            skip(1 days);
            vm.prank(who[i]);
            vault.claimWithdraw(s, 0);
        }
        assertEq(vault.totalSupply(), 0);
        vm.prank(bob);
        vm.expectRevert(ParityVault.FundsReserved.selector);
        vault.deposit(100_000e6, bob, 0);

        // Money that comes back goes to whoever is owed, in parts.
        usd.transfer(address(vault), 1_000e6);
        had = usd.balanceOf(alice);
        vault.payOwed(alice);
        assertApproxEqAbs(usd.balanceOf(alice) - had, 1_000e6, 2);
    }

    // ------------------------------------------------------------------ 2: the rate now, for the length of one call

    function _jump() internal {
        vm.prank(whale);
        MORPHO.withdraw(mp, 20_000_000e6, 0, whale, whale);
        skip(1 minutes);
        book.roll();
    }

    function test_flashCannotMakeALockCheap() public {
        _jump();
        uint256 rate = book.quote(LOCK, 180 days, 400_000e6, 0).rate;
        bytes memory buy = abi.encodeCall(ParityBook.open, (LOCK, 180 days, 400_000e6, 0, 10e18, type(uint256).max, 0, address(this)));
        _flash(true, buy);
        assertFalse(worked);
        assertEq(bytes4(answer), ParityBook.PoolFull.selector);
        skip(1);
        (, ParityBook.Quote memory q) = openAs(alice, LOCK, 180 days, 400_000e6, 0);
        assertApproxEqRel(q.rate, rate, 0.001e18);
    }

    /// Someone with real money can push the rate across a second. An hour or two after a jump that no longer helps either.
    function test_hourlyReadingHoldsAgainstRealMoney() public {
        _jump();
        _hours(2);
        skip(1);
        uint256 rate = book.quote(LOCK, 180 days, 400_000e6, 0).rate;
        vm.prank(whale);
        MORPHO.supply(mp, 20_000_000e6, 0, whale, "");
        skip(1);
        assertGt(book.quote(LOCK, 180 days, 400_000e6, 0).rate * 100, rate * 97);
    }

    function test_closingNeverWaits() public {
        (uint256 a,) = openAs(alice, LOCK, 30 days, 100_000e6, 0);
        MORPHO.accrueInterest(mp);
        assertTrue(oracle.frozen(address(usd)));
        vm.prank(alice);
        book.close(a, 0);
        skip(1);
        assertFalse(oracle.frozen(address(usd)));
    }

    // ------------------------------------------------------------------ 3: leaving just before a loss

    function test_enoughStaysBehindFixedDeposits() public {
        openAs(alice, EARN, 180 days, 250_000e6, 0);
        uint256 s = vault.balanceOf(bob);
        vm.prank(bob);
        vault.requestWithdraw(s);
        uint256 s2 = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(s2);
        skip(1 days);
        vm.prank(bob);
        vault.claimWithdraw(s, 0);
        uint256 most = vault.maxWithdrawable();
        assertLe(vault.totalAssets() - most, 40_000e6);
        assertGe(vault.totalAssets() - most, 25_000e6 + book.atRisk() * 2); // a tenth, on top of what the rate risk needs
        vm.prank(lp);
        vm.expectRevert(ParityVault.FundsReserved.selector);
        vault.claimWithdraw(s2, 0);
        uint256 part = s2 * (most - 1) / vault.convertToAssets(s2);
        vm.prank(lp);
        vault.claimWithdraw(part, 0);
        assertTrue(vault.covers());
    }

    function test_noLargeFixedDepositOnLittleMoney() public {
        uint256 s = vault.balanceOf(bob);
        vm.prank(bob);
        vault.requestWithdraw(s);
        uint256 s2 = vault.balanceOf(lp) * 88 / 100;
        vm.prank(lp);
        vault.requestWithdraw(s2);
        skip(1 days);
        vm.prank(bob);
        vault.claimWithdraw(s, 0);
        vm.prank(lp);
        vault.claimWithdraw(s2, 0); // 15,000 is left
        skip(1);
        uint256 util = book.quote(EARN, 30 days, 200_000e6, 0).utilization;
        assertLt(util, 0.4e18); // the rate risk alone would allow it
        vm.prank(alice);
        vm.expectRevert(ParityBook.VaultFull.selector);
        book.open(EARN, 30 days, 200_000e6, 0, 0, type(uint256).max, 0, alice);
        openAs(alice, EARN, 30 days, 100_000e6, 0);
    }

    // ------------------------------------------------------------------ 4: others cannot choose receipts for you

    function test_othersCannotForceReceipts() public {
        (uint256 a,) = openAs(alice, EARN, 7 days, 100_000e6, 0);
        _hours(8 * 24);
        uint256 due = book.settleValue(a);
        uint256 had = usd.balanceOf(alice);
        _flash(false, abi.encodeCall(ParityBook.settle, (a)));
        assertTrue(worked);
        assertEq(pool.balanceOf(alice), 0);
        assertEq(pool.balanceOf(sink), 0);
        assertEq(vault.owed(alice), due);
        uint256 fee = vault.owed(sink);
        assertGt(fee, 0);
        vault.payOwed(alice); // there is cash again: anyone can have it sent
        vault.payOwed(sink);
        assertEq(usd.balanceOf(alice) - had, due);
        assertEq(usd.balanceOf(sink), fee);
        assertEq(vault.totalOwed(), 0);
    }

    function test_ownerMayTakeReceipts() public {
        (uint256 a,) = openAs(alice, EARN, 7 days, 100_000e6, 0);
        _hours(8 * 24);
        uint256 due = book.settleValue(a);
        drain();
        book.settle(a);
        vault.payOwed(alice); // for anyone else it changes nothing
        assertEq(vault.owed(alice), due);
        vm.prank(alice);
        vault.payOwed(alice);
        assertEq(vault.owed(alice), 0);
        assertApproxEqAbs(pool.balanceOf(alice), due, 2);
    }

    // ------------------------------------------------------------------ 7: rates after a fall

    function test_ratesGoOnAfterAWriteOff() public {
        address bad = _badLoan(20_000_000e6);
        _hours(24);
        (uint256 a,) = openAs(alice, EARN, 180 days, 200_000e6, 0);
        _hours(24);
        _writeOff(bad);
        _hours(9 * 24);
        skip(1);
        (uint256 s, uint256 b) = oracle.spot(address(usd));
        (, uint256 s2, uint256 b2) = oracle.average(address(usd));
        (uint256 s3, uint256 b3) = oracle.anchor(address(usd));
        assertGt(s2 * 10, s * 9);
        assertGt(s3 * 10, s * 5);
        assertGt(b2 * 10, b * 9);
        assertGt(b3, 0);
        // And closing early costs what it should, also inside a loan that pushes the rate down.
        uint256 value = book.closeValue(a);
        vm.prank(alice);
        book.approve(address(book), a);
        vm.prank(alice);
        book.setApprovalForAll(address(this), true);
        _flash(true, abi.encodeCall(ParityBook.close, (a, 0)));
        assertTrue(worked);
        assertLt(abi.decode(answer, (uint256)), value + 200_000e6 / 1000);
    }

    /// Every loan is paid back and Morpho starts its borrow index again from one. The meter goes on with what new loans cost.
    function test_meterGoesOnAfterAllLoansArePaidBack() public {
        _hours(24 * 30);
        uint256 meter = book.meterNow();
        uint256 raw = pool.getReserveNormalizedVariableDebt(address(usd));
        assertGt(raw, 1.001e27);
        (, uint128 shares,) = MORPHO.position(id, borrower);
        vm.prank(borrower);
        MORPHO.repay(mp, 0, shares, borrower, "");
        assertLt(pool.getReserveNormalizedVariableDebt(address(usd)), raw);
        skip(1);
        book.roll();
        assertGe(book.meterNow(), meter);
        vm.prank(borrower);
        MORPHO.borrow(mp, 300_000_000e6, 0, borrower, borrower);
        meter = book.meterNow();
        uint256 before = pool.getReserveNormalizedVariableDebt(address(usd));
        _hours(24 * 5);
        uint256 real = pool.getReserveNormalizedVariableDebt(address(usd)) * 1e18 / before;
        assertApproxEqAbs(book.meterNow() * 1e18 / meter, real, 1e9);
    }

    /// Small falls from rounding, again and again, add nothing to the meter.
    function test_fallsAddNothing() public {
        MORPHO.accrueInterest(mp);
        uint256 snap = vm.snapshotState();
        skip(1 hours);
        uint256 without = book.meterNow();
        vm.revertToState(snap);
        for (uint256 i; i < 200; ++i) {
            vm.prank(borrower);
            MORPHO.repay(mp, 0, 1, borrower, "");
            oracle.poke(address(usd));
        }
        skip(1 hours);
        assertApproxEqRel(book.meterNow(), without, 100);
    }

    // ------------------------------------------------------------------ 8: a pause stands for 48 hours

    function test_unpauseCannotBeKeptReady() public {
        ParityTimelock lock = new ParityTimelock(address(this));
        ParityBook b = new ParityBook(
            IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 250_000e6, address(lock), guard, sink, IRenderer(address(0)), Robinhood.settings()
        );
        bytes memory lift = abi.encodeCall(ParityBook.setPaused, (false));
        for (uint256 i; i < 10; ++i) {
            lock.schedule(address(b), 0, lift, 0, bytes32(i), 2 days + i * 3 days);
        }
        skip(17 days + 1 hours);
        vm.prank(guard);
        b.setPaused(true);
        vm.expectRevert();
        lock.execute(address(b), 0, lift, 0, bytes32(uint256(5)));
        skip(1 days);
        vm.prank(guard);
        b.setPaused(true); // pausing what is paused does not start the clock again
        skip(1 days);
        lock.execute(address(b), 0, lift, 0, bytes32(uint256(5)));
        assertFalse(b.paused());
    }
}
