// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Base} from "../Base.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {ParityToken} from "../../src/testnet/ParityToken.sol";
import {ParityTimelock} from "../../src/ParityTimelock.sol";
import {BurnAuction} from "../../src/BurnAuction.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";

/// The lower findings of the second outside audit, and checks of the design that came out of it.
contract AuditSecondLowsTest is Base {
    uint256 sx;
    uint256 bx;

    function anchorDays() internal pure override returns (uint256) {
        return 7;
    }

    function settleMoney() internal override {
        super.settleMoney();
        (sx, bx) = oracle.current(address(usd));
    }

    function setUp() public {
        deployLocal();
        for (uint256 i; i < 9 * 4; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
        }
        (sx, bx) = oracle.current(address(usd));
    }

    function rates(uint256 s, uint256 b, uint256 time, uint256 every) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        for (uint256 done; done < time;) {
            uint256 step = time - done < 1 hours ? time - done : 1 hours;
            skip(step);
            done += step;
            sx += sx * s / 1e18 * step / 365 days;
            bx += bx * b / 1e18 * step / 365 days;
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(sx));
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(bx));
            if (every != 0 && done % every == 0) book.roll();
        }
    }

    function test_6_nothingIsSoldThatCannotPayBackItsCost() public {
        lpDeposit(1_000_000e6);
        rates(0.15e18, 0.35e18, 8 days, 6 hours);
        vm.expectRevert(ParityBook.NoRate.selector);
        book.quote(CAP, 180 days, 100_000e6, 0.04e18);
        vm.expectRevert(ParityBook.NoRate.selector);
        book.quote(LOCK, 30 days, 100_000e6, 0);
    }

    function test_7_aQuietSpellBooksNoGain() public {
        lpDeposit(1_000_000e6);
        (, ParityBook.Quote memory q) = openAs(alice, LOCK, 7 days, 500_000e6, 0);
        openAs(alice, EARN, 7 days, 250_000e6, 0);
        uint256 shares = vault.balanceOf(lp);
        rates(0.04e18, 0.06e18, q.maturity - vm.getBlockTimestamp() - 1 hours, 6 hours);
        vm.prank(lp);
        vault.requestWithdraw(shares / 2);
        uint256 snap = vm.snapshotState();
        uint256 a = sx;
        uint256 b = bx;
        rates(0.04e18, 0.06e18, 60 hours, 1 hours);
        vm.prank(lp);
        uint256 busy = vault.claimWithdraw(shares / 2, 0);
        vm.revertToState(snap);
        (sx, bx) = (a, b);
        rates(0.04e18, 0.06e18, 60 hours, 0);
        vm.prank(lp);
        uint256 quiet = vault.claimWithdraw(shares / 2, 0);
        assertEq(vault.pendingGain(), 0);
        assertApproxEqAbs(quiet, busy, 5e6);
    }

    /// Money that asked to leave no longer lowers a price, and changing one's mind does not bring it back at once.
    function test_8_waitingMoneyDoesNotCount() public {
        lpDeposit(1_000_000e6);
        ParityBook.Quote memory a = book.quote(LOCK, 30 days, 10_000e6, 0);
        vm.startPrank(lp);
        vault.requestWithdraw(vault.balanceOf(lp) * 9 / 10);
        ParityBook.Quote memory b = book.quote(LOCK, 30 days, 10_000e6, 0);
        assertGt(b.cost, a.cost);
        assertGt(b.utilization, a.utilization * 9);
        vm.expectRevert(ParityVault.NotReadyYet.selector);
        vault.cancelWithdraw();
        skip(1 days);
        b = book.quote(LOCK, 30 days, 10_000e6, 0);
        vault.cancelWithdraw();
        vm.stopPrank();
        assertApproxEqAbs(book.quote(LOCK, 30 days, 10_000e6, 0).cost, b.cost, 1);
        settleMoney();
        assertApproxEqRel(vault.backing(), 1_000_000e6, 0.01e18);
    }

    function test_9_aMarketNobodyCanLeaveIsRefused() public {
        ParityBook.Params memory p = defaults();
        p.maxUtil = 0;
        IERC20 a = vault.receipt();
        IRenderer r = book.renderer();
        vm.expectRevert(ParityVault.NoExit.selector);
        new ParityBook(IERC20Metadata(address(usd)), a, oracle, 1e12, gov, guard, sink, r, p);
    }

    function test_10_theLastToLeaveTakesWhatIsLeft() public {
        lpDeposit(1_000_000e6);
        (uint256 id,) = openAs(alice, LOCK, 180 days, 1_000_000e6, 0);
        vm.prank(alice);
        book.close(id, 0);
        assertGt(vault.pendingGain(), 1_000e6);
        uint256 shares = vault.balanceOf(lp);
        vm.prank(lp);
        vault.requestWithdraw(shares);
        skip(1 days);
        assertGt(vault.pendingGain(), 1_000e6);
        vm.prank(lp);
        vault.claimWithdraw(shares, 0);
        assertLe(vault.grossAssets(), 5);
        assertEq(vault.pendingGain(), 0);
        vm.prank(bob);
        shares = vault.deposit(1_000e6, bob, 0);
        assertApproxEqAbs(vault.convertToAssets(shares), 1_000e6, 5);
    }

    function test_11_sharesCannotBeLostInTheVault() public {
        lpDeposit(1_000e6);
        vm.startPrank(lp);
        vm.expectRevert(ParityVault.NotHere.selector);
        vault.transfer(address(vault), 1);
        vm.expectRevert(ParityVault.NotHere.selector);
        vault.deposit(1_000e6, address(vault), 0);
        vault.transfer(bob, 1);
        vault.requestWithdraw(100);
        skip(1 days);
        vault.cancelWithdraw();
        vm.stopPrank();
    }

    function test_13_theExitLimitKeepsItsMargin() public {
        ParityBook.Params memory p = defaults();
        p.maxUtil = 0.4e18;
        (p.maxLock, p.maxDeposit, p.maxCap) = (1e12, 1e12, 1e12);
        ParityBook b = new ParityBook(IERC20Metadata(address(usd)), vault.receipt(), oracle, 1e12, gov, guard, sink, book.renderer(), p);
        vm.startPrank(gov);
        p.maxUtil = 0.401e18;
        vm.expectRevert(ParityBook.OutOfBounds.selector);
        b.setParams(p);
        p.maxUtil = 0.2e18;
        b.setParams(p);
        p.maxUtil = 0.4e18;
        b.setParams(p);
    }

    function test_14_feesNeverLeaveForNothing() public {
        address[] memory list = new address[](1);
        list[0] = address(usd);
        BurnAuction a = new BurnAuction(IERC20(address(new ParityToken(alice))), 1_000_000e18, list);
        usd.transfer(address(a), 500e6);
        skip(400 days);
        assertEq(a.price(), 1_000e18);
        vm.expectRevert();
        a.buy(list, address(this), 0, type(uint256).max);
        ParityToken t = ParityToken(address(a.token()));
        vm.startPrank(alice);
        t.approve(address(a), 1_000e18);
        a.buy(list, alice, 0, 1_000e18);
        assertEq(a.totalBurned(), 1_000e18);
    }

    function test_15_theWaitCannotBeShortened() public {
        ParityTimelock t = new ParityTimelock(alice);
        bytes memory data = abi.encodeCall(t.updateDelay, (0));
        vm.prank(alice);
        t.schedule(address(t), 0, data, 0, 0, 48 hours);
        skip(48 hours);
        vm.prank(bob);
        t.execute(address(t), 0, data, 0, 0);
        assertEq(t.getMinDelay(), 48 hours);
        vm.prank(alice);
        vm.expectRevert();
        t.schedule(address(book), 0, "", 0, 0, 48 hours - 1);
        vm.prank(bob);
        vm.expectRevert();
        t.schedule(address(book), 0, "", 0, 0, 48 hours);
    }

    function test_16_aDepositHasNoStrike() public {
        lpDeposit(100_000e6);
        vm.expectRevert(ParityBook.BadStrike.selector);
        book.quote(EARN, 30 days, 1_000e6, 123);
    }

    /// Money counts for new positions between half a week and a week after it came, and stops counting when it goes.
    function testFuzz_onlyMoneyThatStayedCounts(uint256 wait) public {
        wait = bound(wait, 0, 14 days);
        lpDeposit(100_000e6);
        vm.prank(bob);
        uint256 mine = vault.deposit(400_000e6, bob, 0);
        skip(wait);
        uint256 counts = vault.backing();
        if (wait < 3.5 days) assertLt(counts, 101_000e6);
        if (wait >= 7 days) assertGt(counts, 499_000e6);
        vm.startPrank(bob);
        vault.requestWithdraw(mine);
        counts = vault.backing();
        assertLt(counts, 101_000e6);
        assertGe(counts, 100_000e6); // the others' money is not touched by his coming and going
        skip(1 days);
        vault.claimWithdraw(mine, 0);
        vault.deposit(400_000e6, bob, 0);
        vm.stopPrank();
        counts = vault.backing();
        assertLt(counts, 101_000e6);
        assertGe(counts, 100_000e6);
    }

    /// What is owed on all locks together is exactly what is owed on each, never above its own ceiling, whatever rates do
    /// and however often anyone looks. An early close can then never book a gain that is not there.
    function testFuzz_owedIsTheSumOfItsParts(uint256[6] memory r, uint256[6] memory n, uint256 seed) public {
        lpDeposit(5_000_000e6);
        uint256[4] memory terms = [uint256(7 days), 30 days, 90 days, 180 days];
        for (uint256 i; i < 6; ++i) {
            r[i] = bound(r[i], 0, r[i] % 2 == 0 ? 0.1e18 : 0.8e18);
            n[i] = bound(n[i], 10e6, 500_000e6);
            uint256 t = terms[uint256(keccak256(abi.encode(seed, i))) % 4];
            vm.prank(alice);
            try book.open(LOCK, t, n[i], 0, 10e18, type(uint256).max, 0, alice) returns (uint256 id, ParityBook.Quote memory) {
                _open.push(id);
            } catch {}
            uint256 every = [uint256(0), 1 hours, 7 hours, 24 hours][uint256(keccak256(abi.encode(seed, i, "e"))) % 4];
            rates(r[i] / 2, r[i], 5 days, every);
            book.roll();
            _check();
        }
    }

    /// Found by the test above: a lock sold for almost all it can pay counted as 0.2% more than that for a few days.
    function test_aPriceNextToTheCeilingStaysBelowIt() public {
        uint256[6] memory r;
        uint256[6] memory n;
        r[0] = 39152415672256525622839329031660507507579300994404002212;
        r[1] = 616706785965;
        r[2] = 5849728011607758190213231664424785358204210443638918725;
        r[3] = 4598605655561768500542552596849620851016709350517499508047560657472229;
        r[4] = 10873;
        r[5] = 113520696035932629793313459665;
        n[0] = 4876400485842767284972949693260623311129969493339231927433818753;
        n[1] = 50287388736820977658821695680788303644201430110;
        n[2] = 98284884435047490946617159448862192144091031796500635256435373101204;
        n[3] = 188835483761826944267302647432231151581177835160342374903250357125197;
        n[4] = 11812671998059924682164198392641728598045861075481309830237574752;
        n[5] = 85290783;
        this.testFuzz_owedIsTheSumOfItsParts(r, n, 69651417709882613560414);
    }

    function _check() internal {
        uint256 value = book.meterNow();
        uint256 sum = book.frozenTotal();
        for (uint256 i; i < _open.length; ++i) {
            uint256 id = _open[i];
            ParityBook.Position memory p = book.position(id);
            if (p.maturity <= block.timestamp) {
                assertLe(book.settleValue(id), p.maxPayout);
                continue;
            }
            uint256 left = uint256(p.paid) * (p.maturity - block.timestamp) / (p.maturity - p.start);
            uint256 one = left + uint256(p.notional) * (value - p.startIndex) / p.startIndex;
            assertLe(one, uint256(p.maxPayout) + 2, "one position above its own ceiling");
            sum += one;
        }
        assertApproxEqAbs(book.liabilities(), sum, 20);
        assertLe(book.liabilities(), book.reserved() + 20);
        uint256 total = vault.totalAssets();
        uint256 paid;
        for (uint256 i; i < 5; ++i) {
            vm.prank(bob);
            try book.open(LOCK, 7 days, 90_000e6, 0, 10e18, type(uint256).max, 0, bob) returns (uint256 id, ParityBook.Quote memory q) {
                uint256 back = book.closeValue(id);
                paid += q.cost - back;
                vm.prank(bob);
                book.close(id, 0);
            } catch {
                break;
            }
        }
        assertGe(vault.totalAssets() + 20, total, "opening and closing took from depositors");
        assertLe(vault.pendingGain(), paid + _pendingBefore + 20);
        _pendingBefore += paid;
    }

    uint256 _pendingBefore;
    uint256[] _open;
}
