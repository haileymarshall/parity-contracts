// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ParityBook, IRenderer} from "src/ParityBook.sol";
import {ParityVault} from "src/ParityVault.sol";
import {ParityTimelock} from "src/ParityTimelock.sol";
import {PositionRenderer} from "src/PositionRenderer.sol";
import {ILendingPool} from "src/interfaces/ILendingPool.sol";
import {TestPool, TestStable} from "src/testnet/TestPool.sol";

contract StaleRequestProof is Test {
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

    function remock() internal {
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(sx));
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(bx));
    }

    function hold(uint256 s, uint256 b, uint256 time, uint256 every) internal {
        spot(s, b);
        for (uint256 done; done < time;) {
            uint256 step = every == 0 || time - done < every ? time - done : every;
            skip(step);
            done += step;
            sx += sx * s / 1e18 * step / 365 days;
            bx += bx * b / 1e18 * step / 365 days;
            remock();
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

    /// lp and carol put in the same money on the same day and ask to leave on the same day. Both miss the claim window.
    /// carol kept 1e6 shares (one millionth of a dollar) and renews with them; lp asked for everything, has nothing to ask
    /// with, and must cancel and ask again. lp then leaves without any part of the pending gain.
    function test_aStaleRequestForEverythingKeepsItsPartOfTheGain() public {
        uint256 sa = dep(lp, 100_000e6);
        uint256 sc = dep(carol, 100_000e6);
        dep(eve, 50_000e6);
        hold(S, B, 9 days, 6 hours);
        (uint256 id,) = op(alice, LOCK, 180 days, 300_000e6, 0);
        ask(lp, sa);
        ask(carol, sc - 1e6);
        hold(S, B, 3 days + 1 hours, 6 hours); // the window of both has passed
        // lp renews by whatever way the vault offers: asking again with nothing, or cancelling and asking again.
        vm.startPrank(lp);
        try vault.requestWithdraw(0) {}
        catch {
            vault.cancelWithdraw();
            vault.requestWithdraw(sa);
        }
        vm.stopPrank();
        ask(carol, 1e6);
        vm.prank(alice);
        book.close(id, 0); // the vault gains about 1,226 USDC, shared out over a week
        assertGt(vault.pendingGain(), 1_000e6);
        hold(S, B, 1 days, 6 hours);
        uint256 gotLp = claim(lp, sa);
        uint256 gotCarol = claim(carol, sc);
        emit log_named_decimal_uint("lp    ", gotLp, 6);
        emit log_named_decimal_uint("carol ", gotCarol, 6);
        assertGe(gotLp + 1e6, gotCarol, "lp left without their part of the gain");
    }
}
