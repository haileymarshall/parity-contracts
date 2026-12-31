// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;
import {Test, console2} from "forge-std/Test.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";
import {ILendingPool} from "../../src/interfaces/ILendingPool.sol";
import {TestPool, TestStable} from "../../src/testnet/TestPool.sol";

/// deposit -> open -> requestWithdraw -> one day -> claimWithdraw: risk is sold at the spread of money that is gone a day later.
contract JitSpread is Test {
    TestPool lender; TestStable usd; RateOracle oracle; ParityBook book; ParityVault vault; address aTok;
    address lp = makeAddr("lp"); address alice = makeAddr("alice"); address bob = makeAddr("bob"); address carol = makeAddr("carol"); address eve = makeAddr("eve");
    address gov = makeAddr("gov");
    uint256 supplyX; uint256 borrowX;
    ParityBook.Kind constant LOCK = ParityBook.Kind.LOCK;
    ParityBook.Kind constant EARN = ParityBook.Kind.EARN;
    ParityBook.Kind constant CAP = ParityBook.Kind.CAP;
    uint256 constant MAX = type(uint256).max;

    function P() internal pure returns (ParityBook.Params memory) {
        return ParityBook.Params({width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18,
            maxEarn: 0.045e18, minBorrow: 0.06e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6});
    }
    function mk(ParityBook.Params memory p) internal {
        book = new ParityBook(IERC20Metadata(address(usd)), IERC20(aTok), oracle, 250_000e6, gov, makeAddr("guard"), makeAddr("sink"),
            IRenderer(address(new PositionRenderer())), p);
        vault = book.vault();
        address[5] memory who = [lp, alice, bob, carol, eve];
        for (uint256 i; i < 5; ++i) {
            usd.mint(who[i], 10_000_000e6);
            vm.startPrank(who[i]); usd.approve(address(book), MAX); usd.approve(address(vault), MAX); vm.stopPrank();
        }
    }
    function setUp() public virtual {
        vm.warp(1_798_600_000);
        lender = new TestPool();
        usd = new TestStable("Test USD", "tUSD", address(lender));
        aTok = lender.list(address(usd), 0.04e18, 0.06e18, 0, 0);
        oracle = new RateOracle(lender, 24 hours, 7);
        mk(P());
        oracle.poke(address(usd));
        (supplyX, borrowX) = oracle.current(address(usd));
        _hold(0.04e18, 0.06e18, 9 days);
    }
    function _run(uint256 s, uint256 b, uint256 time) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        skip(time);
        supplyX += supplyX * s / 1e18 * time / 365 days;
        borrowX += borrowX * b / 1e18 * time / 365 days;
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(supplyX));
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(borrowX));
    }
    function _hold(uint256 s, uint256 b, uint256 time) internal {
        for (uint256 done; done < time;) {
            uint256 step = time - done < 1 hours ? time - done : 1 hours;
            _run(s, b, step); done += step; book.roll();
        }
    }
    function dep(address w, uint256 a) internal returns (uint256 s) { vm.prank(w); s = vault.deposit(a, w, 0); }
    function op(address w, ParityBook.Kind k, uint256 t, uint256 n, uint256 st) internal returns (uint256 id, ParityBook.Quote memory q) {
        vm.prank(w); (id, q) = book.open(k, t, n, st, k == EARN ? 0 : 10e18, MAX, 0, w);
    }


    function test_priceComesFromMoneyThatStays() public {
        dep(lp, 100_000e6);
        _hold(0.04e18, 0.06e18, 8 days); // let the money settle, so that positions can open at all
        ParityBook.Quote memory honest = book.quote(LOCK, 180 days, 500_000e6, 0);
        // Any fix may refuse one of these steps; then the trade below is not possible and nothing is wrong.
        vm.prank(eve);
        try vault.deposit(149_000e6, eve, 0) returns (uint256 s) {
            vm.prank(eve);
            try book.open(LOCK, 180 days, 500_000e6, 0, 10e18, MAX, 0, eve) returns (uint256, ParityBook.Quote memory q) {
                vm.prank(eve);
                try vault.requestWithdraw(s) {} catch { return; }
                _hold(0.04e18, 0.06e18, 1 days);
                vm.prank(eve);
                try vault.claimWithdraw(s, 0) returns (uint256 got) {
                    console2.log("cost quoted on the lp's money / paid by eve", honest.cost, q.cost);
                    console2.log("utilization quoted: honest / eve           ", honest.utilization, q.utilization);
                    console2.log("eve's 149,000 deposit, back after one day  ", got);
                    console2.log("lp is left with: atRisk / totalAssets      ", book.atRisk(), vault.totalAssets());
                    assertGe(q.cost, honest.cost * 99 / 100, "risk priced on money that left a day later");
                } catch {}
            } catch {}
        } catch {}
    }

    function test_thoseWhoStayCarryAtMostExitUtil() public {
        dep(lp, 60_000e6);
        uint256 s = dep(carol, 190_000e6);
        _hold(0.04e18, 0.06e18, 30 days); // the deposit is not fresh, whatever a fix asks of fresh deposits
        op(carol, LOCK, 180 days, 500_000e6, 0);
        op(carol, CAP, 180 days, 500_000e6, 0.06e18);
        _hold(0.04e18, 0.06e18, 120 days);
        vm.prank(carol); vault.requestWithdraw(s);
        _hold(0.04e18, 0.06e18, 1 days);
        uint256 x = vault.convertToShares(vault.maxWithdrawable());
        vm.prank(carol); vault.claimWithdraw(x < s ? x : s, 0);
        uint256 stake = book.reserved() - book.liabilities();
        console2.log("left / what positions can still cost", vault.totalAssets(), stake);
        assertLe(stake * 1e18, (vault.totalAssets() + 1e6) * vault.exitUtil(), "above exitUtil");
    }
}
