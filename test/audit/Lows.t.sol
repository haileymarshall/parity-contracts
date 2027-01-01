// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Base} from "../Base.sol";
import {ParityBook} from "../../src/ParityBook.sol";
import {ParityToken} from "../../src/testnet/ParityToken.sol";
import {BurnAuction} from "../../src/BurnAuction.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";

contract Worthless {
    function balanceOf(address) external pure returns (uint256) {
        return 1;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// The lower findings of the first outside audit, each as a test that failed before its fix.
contract AuditLowsTest is Base {
    uint256 sx;
    uint256 bx;

    function anchorDays() internal pure override returns (uint256) {
        return 7;
    }

    function setUp() public {
        deployLocal();
        for (uint256 i; i < 9 * 24; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        (sx, bx) = oracle.current(address(usd));
    }

    function settleMoney() internal override {
        super.settleMoney();
        (sx, bx) = oracle.current(address(usd));
    }

    function rates(uint256 s, uint256 b, uint256 time) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        for (uint256 done; done < time;) {
            uint256 step = time - done < 1 days ? time - done : 1 days;
            skip(step);
            done += step;
            sx += sx * s / 1e18 * step / 365 days;
            bx += bx * b / 1e18 * step / 365 days;
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(sx));
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(bx));
        }
    }

    function test_5_aQuietWeekNeverStopsClosing() public {
        lpDeposit(100_000e6);
        (uint256 id,) = openAs(alice, LOCK, 30 days, 100_000e6, 0);
        skip(8 days);
        book.roll();
        assertGt(book.closeValue(id), 0);
        vm.prank(alice);
        book.close(id, 0);
    }

    function test_6_interestAlreadyCountedIsNotHeldTwice() public {
        lpDeposit(250_000e6);
        openAs(alice, LOCK, 180 days, 500_000e6, 0);
        for (uint256 i; i < 90; ++i) {
            rates(0.12e18, 0.16e18, 1 days);
            book.roll();
        }
        assertEq(vault.exitUtil(), 1e18); // this setup allows leaving down to full cover
        // Since the fifth audit a tenth of what belongs to positions stays as well, for loans that Morpho may write off.
        assertApproxEqAbs(vault.maxWithdrawable() + book.liabilities() / 10, vault.freeAssets(), 5);
    }

    function test_7_aFlatRateNeverBeatsTheLock() public {
        lpDeposit(250_000e6);
        for (uint256 i; i < 9; ++i) {
            rates(0.1e18, 0.14e18, 1 days);
            oracle.poke(address(usd));
        }
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, LOCK, 180 days, 20_000e6, 0);
        for (uint256 i; i < 180; ++i) {
            rates(0.1e18, 0.14e18, 1 days);
            oracle.poke(address(usd));
        }
        if (vm.getBlockTimestamp() < q.maturity) rates(0.1e18, 0.14e18, q.maturity - vm.getBlockTimestamp());
        assertLt(book.settle(id), q.cost);
    }

    function test_8_aWorthlessTokenDoesNotRestartTheAuction() public {
        address[] memory list = new address[](1);
        list[0] = address(usd);
        BurnAuction a = new BurnAuction(new ParityToken(address(this)), 1_000_000e18, list);
        a.token().approve(address(a), type(uint256).max);
        usd.transfer(address(a), 5_000e6);
        skip(4 days);
        list[0] = address(new Worthless());
        vm.expectRevert(BurnAuction.NothingToBuy.selector);
        a.buy(list, bob, 0, 1_000e18);
        assertEq(a.epoch(), 0);
    }

    function test_9_guardianCanPauseButNotUnpause() public {
        vm.prank(guard);
        book.setPaused(true);
        vm.prank(guard);
        vm.expectRevert(ParityBook.OnlyGovernor.selector);
        book.setPaused(false);
        vm.prank(gov);
        vm.expectRevert(ParityBook.Paused.selector);
        book.setPaused(false);
        skip(48 hours);
        vm.prank(gov);
        book.setPaused(false);
        assertFalse(book.paused());
    }

    function test_10_arrivingAfterAnEarlyCloseEarnsNothingFromIt() public {
        lpDeposit(100_000e6);
        (uint256 id,) = openAs(alice, LOCK, 180 days, 300_000e6, 0);
        vm.prank(alice);
        book.close(id, 0);
        assertGt(vault.pendingGain(), 100e6);
        uint256 shares = vault.convertToShares(150_000e6);
        vm.startPrank(bob);
        vault.deposit(150_000e6, bob, shares);
        vault.requestWithdraw(shares);
        skip(1 days);
        uint256 got = vault.claimWithdraw(shares, 0);
        vm.stopPrank();
        assertLt(got, 150_000e6 + 25e6, "more than a day of Morpho's own interest");
        skip(7 days);
        assertGt(vault.convertToAssets(vault.balanceOf(lp)), 100_000e6);
    }

    function test_10b_aNewcomerIsWholeOnceTheGainIsShared() public {
        lpDeposit(100_000e6);
        (uint256 id,) = openAs(alice, LOCK, 180 days, 300_000e6, 0);
        vm.prank(alice);
        book.close(id, 0);
        vm.prank(bob);
        uint256 shares = vault.deposit(150_000e6, bob, 0);
        skip(7 days);
        assertGe(vault.convertToAssets(shares), 150_000e6);
    }

    function test_11_yearsOfSilenceCanBeCaughtUp() public {
        lpDeposit(100_000e6);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, LOCK, 30 days, 10_000e6, 0);
        skip(1500 days);
        uint256 calls;
        while (true) {
            uint256 g = gasleft();
            try oracle.catchUp(address(usd)) {
                ++calls;
                assertLt(g - gasleft(), 8_000_000);
            } catch {
                break;
            }
        }
        assertEq(calls, 14);
        while (book.lastDay() < block.timestamp / 1 days) {
            uint256 before = gasleft();
            book.rollTo(book.lastDay() + 300);
            assertLt(before - gasleft(), 8_000_000);
        }
        for (uint256 d = q.maturity / 1 days; d <= block.timestamp / 1 days; d += 50) {
            (, uint128 x) = oracle.midnight(address(usd), d);
            assertGt(x, 0);
        }
        assertGt(book.settle(id), 0);
        vm.expectRevert(RateOracle.NotReady.selector);
        oracle.catchUp(address(usd));
    }

    function test_13_settingsHaveFloors() public {
        ParityBook.Params memory p = defaults();
        p.width = 0.01e18;
        vm.startPrank(gov);
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        book.setParams(p);
        p = defaults();
        p.vol = 0.02e18;
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        book.setParams(p);
        p = defaults();
        p.ceiling = 0.3e18; // fixed at deploy
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        book.setParams(p);
        vm.stopPrank();
        // Raising the limit for new positions past the exit limit would lock depositors in.
        p = defaults();
        p.maxUtil = 0.4e18;
        (p.maxLock, p.maxDeposit, p.maxCap) = (1e12, 1e12, 1e12);
        ParityBook b = new ParityBook(IERC20Metadata(address(usd)), vault.receipt(), oracle, 1e12, gov, guard, sink, book.renderer(), p);
        p.maxUtil = 0.51e18;
        vm.prank(gov);
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        b.setParams(p);
    }

    /// The cautious index can sit below where a position started. It must then pay nothing, not get stuck.
    function test_aLateMidnightNeverGetsAPositionStuck() public {
        lpDeposit(250_000e6);
        for (uint256 i; i < 3; ++i) {
            rates(0, 0, 1 days);
            oracle.poke(address(usd));
        }
        rates(0.05e18, 0.15e18, 50 minutes); // too soon for a new reading, so the last one still says the rate was zero
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, LOCK, 7 days, 10_000e6, 0);
        rates(0, 0, q.maturity + 2 days - block.timestamp);
        uint256 shown = book.settleValue(id);
        assertEq(book.settle(id), shown);
        assertEq(book.reserved(), 0);
        assertEq(book.frozenTotal(), 0);
    }

    function testFuzz_previewMatchesPayoutHoweverLate(uint256 gap, uint256 late, uint256 b1, uint256 b2) public {
        gap = bound(gap, 1 hours, 6 days);
        late = bound(late, 0, 30 days);
        b1 = bound(b1, 0, 0.5e18);
        b2 = bound(b2, 0, 0.5e18);
        lpDeposit(250_000e6);
        (uint256 id, ParityBook.Quote memory q) = openAs(alice, LOCK, 7 days, 100_000e6, 0);
        rates(b1 / 2, b1, q.maturity - gap - block.timestamp);
        oracle.poke(address(usd));
        rates(b2 / 2, b2, gap);
        uint256 snap = vm.snapshotState();
        uint256 onTime = book.settle(id);
        vm.revertToState(snap);
        rates(0.2e18, 0.4e18, late);
        uint256 shown = book.settleValue(id);
        uint256 got = book.settle(id);
        assertEq(got, shown);
        // Rates after the end bring at most what six hours of them can blur, or what the rate before the silence would have.
        if (b1 < 0.07e18) b1 = 0.07e18;
        assertLe(got, onTime + 28e6 + uint256(100_000e6) * b1 / 1e18 * gap / 365 days);
        assertGe(vault.grossAssets() + 2, book.reserved());
    }
}
