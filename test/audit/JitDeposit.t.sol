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
contract JitDepositProof is Test {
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

    /// Money counts only once it has settled.
    function _settle() internal {
        for (uint256 i; i < 29; ++i) {
            skip(6 hours);
            book.roll();
        }
    }

    /// A deposit made for one day lets its owner open positions the real depositors could never back, at a spread
    /// priced on the borrowed size, and then leave. Utilisation must stay inside maxUtil (40%) once they are gone.
    function test_oneDayDepositMustNotLeaveDepositorsPastMaxUtil() public {
        vm.prank(lp);
        vault.deposit(60_000e6, lp, 0);
        _settle();
        // Against the 60,000 that really stays, a 500,000 lock for 180 days is refused: 41% > 40%.
        ParityBook.Quote memory alone = book.quote(ParityBook.Kind.LOCK, 180 days, 500_000e6, 0);
        assertGt(alone.utilization, 0.4e18, "refused on real deposits");

        vm.startPrank(eve);
        uint256 shares = vault.deposit(189_000e6, eve, 0);
        vault.requestWithdraw(shares);
        skip(1 days);
        uint256 lockCost;
        try book.open(ParityBook.Kind.LOCK, 180 days, 500_000e6, 0, 10e18, type(uint256).max, 0, eve) returns (uint256, ParityBook.Quote memory q) {
            lockCost = q.cost;
        } catch {}
        try book.open(ParityBook.Kind.CAP, 180 days, 500_000e6, 0.04e18, 10e18, type(uint256).max, 0, eve) {} catch {}
        try vault.claimWithdraw(shares, 0) {} catch {}
        vm.stopPrank();

        emit log_named_uint("lock cost priced on real deposits", alone.cost);
        emit log_named_uint("lock cost eve paid", lockCost);
        emit log_named_uint("atRisk", book.atRisk());
        emit log_named_uint("depositor equity left", vault.totalAssets());
        emit log_named_uint("lp can withdraw", vault.maxWithdrawable());
        assertEq(lockCost, 0, "opened against money that was leaving");
        assertLe(book.atRisk() * 1e18, 0.4e18 * vault.totalAssets(), "utilisation above maxUtil after the withdrawal");
    }

    /// The same, but asking to leave only after opening. Then the exit limit holds: a little above maxUtil, never more.
    function test_leavingAfterOpeningStopsAtTheExitLimit() public {
        vm.prank(lp);
        vault.deposit(60_000e6, lp, 0);
        vm.startPrank(eve);
        uint256 shares = vault.deposit(189_000e6, eve, 0);
        vm.stopPrank();
        _settle();
        vm.startPrank(eve);
        book.open(ParityBook.Kind.LOCK, 180 days, 500_000e6, 0, 10e18, type(uint256).max, 0, eve);
        book.open(ParityBook.Kind.CAP, 180 days, 500_000e6, 0.04e18, 10e18, type(uint256).max, 0, eve);
        vault.requestWithdraw(shares);
        skip(1 days);
        vm.expectRevert(ParityVault.FundsReserved.selector);
        vault.claimWithdraw(shares, 0);
        uint256 part = vault.convertToShares(vault.maxWithdrawable()) * 999 / 1000;
        vault.claimWithdraw(part, 0);
        vm.stopPrank();
        assertLe(book.atRisk() * 1e18, vault.exitUtil() * (vault.totalAssets() + 1e6), "past the exit limit");
        assertEq(vault.exitUtil(), 0.5e18);
    }
}
