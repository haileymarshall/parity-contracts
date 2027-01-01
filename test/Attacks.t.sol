// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.sol";
import {ParityBook} from "../src/ParityBook.sol";
import {ParityVault} from "../src/ParityVault.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityToken} from "../src/testnet/ParityToken.sol";
import {BurnAuction} from "../src/BurnAuction.sol";
import {ILendingPool} from "../src/interfaces/ILendingPool.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Every attack found in review, kept so it can never come back.
contract AttacksTest is Base {
    uint256 supplyX;
    uint256 borrowX;

    function anchorDays() internal pure override returns (uint256) {
        return 7;
    }

    function setUp() public {
        deployLocal();
        vm.expectRevert(RateOracle.NotReady.selector);
        oracle.band(address(usd)); // nothing can open before a week of history
        for (uint256 i; i < 8 * 24; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        (supplyX, borrowX) = oracle.current(address(usd));
    }

    /// Hold Morpho's rates at `s` and `b` a year for `time`, with readings on the way.
    function _hold(uint256 s, uint256 b, uint256 time) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        for (uint256 done; done < time; done += 1 hours) {
            skip(1 hours);
            supplyX += supplyX * s / 1e18 * 1 hours / 365 days;
            borrowX += borrowX * b / 1e18 * 1 hours / 365 days;
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(supplyX));
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(borrowX));
            book.roll();
        }
    }

    function settleMoney() internal override {
        super.settleMoney();
        (supplyX, borrowX) = oracle.current(address(usd));
    }

    function _refuse(address who) internal {
        vm.mockCallRevert(address(usd), abi.encodeWithSelector(IERC20.transfer.selector, who), "blocked");
    }

    function test_heldRateNeverSellsARichFixedDeposit() public {
        lpDeposit(1_000_000e6);
        _hold(0.03e18, 0.05e18, 24 hours);
        uint256 fair = book.quote(EARN, 180 days, 100_000e6, 0).rate;
        _hold(0.43e18, 0.48e18, 7 hours);
        assertLt(book.quote(EARN, 180 days, 100_000e6, 0).rate, fair + 0.025e18);
        _hold(0.43e18, 0.48e18, 10 days);
        assertLe(book.quote(EARN, 180 days, 100_000e6, 0).rate, 0.08e18); // the hard limit
    }

    function test_heldRateNeverMakesALockWorthMoreThanItEarned() public {
        lpDeposit(1_000_000e6);
        _hold(0.03e18, 0.05e18, 24 hours);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, LOCK, 180 days, 1_000_000e6, 0);
        (, uint256 i0) = oracle.current(address(usd));
        _hold(0.43e18, 0.48e18, 7 hours);
        (, uint256 i1) = oracle.current(address(usd));
        uint256 accrued = 1_000_000e6 * (i1 - i0) / i0;
        assertLe(book.closeValue(id), q.cost + accrued);
    }

    function test_settingsNeverRepriceOpenPositions() public {
        lpDeposit(1_000_000e6);
        (uint256 id,) = openAs(alice, CAP, 180 days, 1_000_000e6, 0.1e18);
        (uint256 e,) = openAs(alice, EARN, 180 days, 100_000e6, 0);
        uint256 a = book.closeValue(id);
        uint256 b = book.closeValue(e);
        ParityBook.Params memory p = defaults();
        p.vol = 0.3e18;
        p.feeRate = 0.01e18;
        p.minBorrow = 0.1e18;
        vm.prank(gov);
        book.setParams(p);
        assertEq(book.closeValue(id), a);
        assertEq(book.closeValue(e), b);
    }

    function test_aRefusedHolderFreezesNothing() public {
        lpDeposit(100_000e6);
        address bad = makeAddr("bad");
        vm.prank(alice);
        (uint256 id, ParityBook.Quote memory q) = book.open(EARN, 7 days, 50_000e6, 0, 0, type(uint256).max, 0, bad);
        _refuse(bad);
        vm.warp(q.maturity);
        book.settle(id);
        assertEq(book.reserved(), 0);
        assertEq(vault.owed(bad), q.maxPayout);
        uint256 shares = vault.balanceOf(lp);
        vm.startPrank(lp);
        vault.requestWithdraw(shares);
        skip(1 days);
        vault.claimWithdraw(shares, 99_900e6);
        vm.stopPrank();
        assertGe(vault.grossAssets() + vault.totalOwed() + 5, q.maxPayout);
        // still refused: nothing is lost
        vault.payOwed(bad);
        assertEq(vault.owed(bad), q.maxPayout);
        vm.clearMockedCalls();
        vault.payOwed(bad);
        assertEq(usd.balanceOf(bad), q.maxPayout);
        assertEq(vault.totalOwed(), 0);
        vm.expectRevert(ParityVault.ZeroAmount.selector);
        vault.payOwed(bad);
    }

    function test_aRefusedFeeSinkFreezesNothing() public {
        lpDeposit(100_000e6);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, EARN, 7 days, 10_000e6, 0);
        _refuse(sink);
        openAs(alice, LOCK, 7 days, 10_000e6, 0);
        vm.warp(q.maturity);
        book.settle(id);
        assertGt(vault.owed(sink), 0);
    }

    function test_owedNeverPassesTheCeiling() public {
        lpDeposit(1_000_000e6);
        _hold(0.03e18, 0.05e18, 24 hours);
        openAs(alice, LOCK, 7 days, 5_000_000e6, 0);
        _hold(0.5e18, 0.6e18, 6 days);
        assertLe(book.liabilities(), book.reserved());
        assertGt(vault.totalAssets(), 900_000e6);
    }

    function test_aFarCapDoesNotHideAWinningOne() public {
        lpDeposit(1_000_000e6);
        _hold(0.03e18, 0.05e18, 24 hours);
        openAs(alice, CAP, 30 days, 1_000_000e6, 0.04e18);
        _hold(0.2e18, 0.24e18, 5 days);
        uint256 before = book.liabilities();
        assertGt(before, 2_700e6);
        openAs(alice, CAP, 180 days, 1_000_000e6, 0.15e18);
        assertGt(book.liabilities(), before);
    }

    function test_depositingJustBeforeACloseTakesNothing() public {
        lpDeposit(1_000_000e6);
        (uint256 id,) = openAs(alice, LOCK, 180 days, 5_000_000e6, 0);
        vm.startPrank(alice);
        uint256 shares = vault.deposit(5_000_000e6, alice, 0);
        book.close(id, 0);
        assertGt(vault.pendingGain(), 10_000e6);
        assertLe(vault.convertToAssets(shares), 5_000_000e6 + 1);
        vm.stopPrank();
        uint256 a = vault.totalAssets();
        skip(7 days);
        assertEq(vault.pendingGain(), 0);
        assertGt(vault.totalAssets(), a + 10_000e6);
    }

    function test_aReadyWithdrawalGoesStale() public {
        lpDeposit(100_000e6);
        uint256 shares = vault.balanceOf(lp);
        vm.startPrank(lp);
        vault.requestWithdraw(shares);
        skip(3 days + 1);
        vm.expectRevert(ParityVault.TooLate.selector);
        vault.claimWithdraw(shares, 0);
        vault.cancelWithdraw();
        vault.requestWithdraw(shares);
        skip(1 days);
        vault.claimWithdraw(shares, 0);
        vm.stopPrank();
    }

    function test_slicingSavesNothing() public {
        lpDeposit(1_000_000e6);
        uint256 snap = vm.snapshotState();
        (, ParityBook.Quote memory one) = openAs(alice, LOCK, 180 days, 4_000_000e6, 0);
        vm.revertToState(snap);
        uint256 sum;
        for (uint256 i; i < 20; ++i) {
            (, ParityBook.Quote memory q) = openAs(alice, LOCK, 180 days, 200_000e6, 0);
            sum += q.cost;
        }
        assertApproxEqRel(sum, one.cost, 0.015e18);
    }

    function test_totalSizeHasALimit() public {
        lpDeposit(9_000_000e6);
        ParityBook.Params memory p = defaults();
        p.maxLock = 1_000_000e6;
        vm.prank(gov);
        book.setParams(p);
        (uint256 id,) = openAs(alice, LOCK, 30 days, 900_000e6, 0);
        vm.prank(bob);
        vm.expectRevert(ParityBook.MarketFull.selector);
        book.open(LOCK, 30 days, 200_000e6, 0, 10e18, type(uint256).max, 0, bob);
        vm.prank(alice);
        book.close(id, 0);
        assertEq(book.openNotional(LOCK), 0);
        openAs(bob, CAP, 30 days, 5_000_000e6, 0.15e18); // filling one kind leaves the others open
        openAs(bob, LOCK, 30 days, 200_000e6, 0);
    }

    function test_nothingOpensWhileMorphoIsPausedOrFrozen() public {
        lpDeposit(100_000e6);
        for (uint256 bit = 57; bit <= 60; bit += 3) {
            ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
            d.configuration = d.configuration | (1 << bit);
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
            vm.prank(alice);
            vm.expectRevert(ParityBook.PoolFull.selector);
            book.open(LOCK, 30 days, 1_000e6, 0, 10e18, type(uint256).max, 0, alice);
            vm.clearMockedCalls();
        }
    }

    function test_payoutFloorIsKept() public {
        lpDeposit(100_000e6);
        uint256 shown = book.quote(CAP, 30 days, 10_000e6, 0.08e18).maxPayout;
        vm.prank(alice);
        vm.expectPartialRevert(ParityBook.PayoutTooLow.selector);
        book.open(CAP, 30 days, 10_000e6, 0.08e18, 10e18, type(uint256).max, shown + 1, alice);
    }

    function test_onlyTheFiveStrikes() public {
        lpDeposit(100_000e6);
        vm.expectRevert(ParityBook.BadStrike.selector);
        book.quote(CAP, 30 days, 10_000e6, 0.05e18);
    }

    function test_whatFitsGoesIn() public {
        vm.mockCallRevert(address(lender), abi.encodeCall(ILendingPool.supply, (address(usd), 100_000e6, address(vault), 0)), "cap");
        lpDeposit(100_000e6);
        assertEq(usd.balanceOf(address(vault)), 75_000e6);
    }

    function test_auctionCannotBeResetForFree() public {
        address[] memory fees = new address[](1);
        fees[0] = address(usd);
        BurnAuction a = new BurnAuction(IERC20(address(new ParityToken(alice))), 1_000_000e18, fees);
        skip(4 days);
        uint256 price = a.price();
        vm.startPrank(alice);
        a.token().approve(address(a), price);
        vm.expectRevert(BurnAuction.NothingToBuy.selector);
        a.buy(new address[](0), alice, 0, price);
        vm.stopPrank();
    }
}
