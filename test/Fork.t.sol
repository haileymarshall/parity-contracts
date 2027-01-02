// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ParityTimelock} from "../src/ParityTimelock.sol";
import {DeployMainnet, DeployAuction, Robinhood} from "../script/DeployMainnet.s.sol";
import {ParityOrders} from "../src/ParityOrders.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../src/ParityBook.sol";
import {ParityVault} from "../src/ParityVault.sol";
import {PositionRenderer} from "../src/PositionRenderer.sol";
import {ILendingPool} from "../src/interfaces/ILendingPool.sol";
import {ParityToken} from "../src/testnet/ParityToken.sol";
import {MorphoPool} from "../src/MorphoPool.sol";
import {BurnAuction} from "../src/BurnAuction.sol";

/// @dev Runs against the real Morpho on Robinhood Chain: ROBINHOOD_RPC=... forge test --mc ForkTest
contract ForkTest is Test {
    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);
    }

    /// The market is the one we think it is.
    function test_market() public {
        MorphoPool pool = new MorphoPool(Robinhood.MORPHO, Robinhood.MARKET);
        assertEq(pool.asset(), Robinhood.USDG);
        assertEq(IERC20Metadata(pool.collateral()).symbol(), "USDe");
        assertEq(pool.lltv(), 0.915e18);
        ILendingPool.ReserveData memory d = pool.getReserveData(Robinhood.USDG);
        console.log("borrow and supply rate, bp a year:", d.currentVariableBorrowRate / 1e23, d.currentLiquidityRate / 1e23);
        assertGt(d.currentVariableBorrowRate, d.currentLiquidityRate);
    }

    function test_usdg() public {
        _run(Robinhood.USDG);
    }

    function _run(address asset) internal {
        MorphoPool pool = new MorphoPool(Robinhood.MORPHO, Robinhood.MARKET);
        RateOracle oracle = new RateOracle(pool, 6 hours, 7);
        ParityBook.Params memory p = ParityBook.Params(0.03e18, 0.002e18, 0.5e18, 0.04e18, 0.25e18, 0.8e18, 0.08e18, 0.02e18, 1_000_000e6, 1_000_000e6, 1_000_000e6);
        ParityBook book = new ParityBook(IERC20Metadata(asset), IERC20(address(pool)), oracle, 1_000_000e6, address(1), address(2), address(3), IRenderer(new PositionRenderer()), p);
        ParityVault vault = book.vault();
        vm.prank(address(Robinhood.MORPHO));
        IERC20(asset).transfer(address(this), 60_000e6);
        IERC20(asset).approve(address(book), type(uint256).max);
        IERC20(asset).approve(address(vault), type(uint256).max);
        oracle.poke(asset);
        vm.expectRevert(RateOracle.NotReady.selector);
        oracle.band(asset);
        vault.deposit(30_000e6, address(this), 0);
        assertApproxEqAbs(vault.grossAssets(), 30_000e6, 3);
        for (uint256 i; i < 8 * 4; ++i) {
            skip(6 hours);
            oracle.poke(asset);
        }
        skip(1 hours);
        bool full = IERC20(asset).balanceOf(address(vault)) != 0;
        console.log(full ? "Morpho is not taking deposits" : "Morpho is taking deposits");
        (uint256 a, ParityBook.Quote memory q) = book.open(ParityBook.Kind.LOCK, 30 days, 100_000e6, 0, 1e18, type(uint256).max, 0, address(5));
        (, uint256 i0) = oracle.current(asset);
        console.log("30d lock, bp a year:", q.rate / 1e14);
        uint256 e = type(uint256).max;
        skip(1); // Morpho was used this second
        try book.open(ParityBook.Kind.EARN, 30 days, 5_000e6, 0, 0, type(uint256).max, 0, address(5)) returns (uint256 id, ParityBook.Quote memory qe) {
            e = id;
            assertFalse(full);
            console.log("30d earn, bp a year:", qe.rate / 1e14);
        } catch {
            assertTrue(full);
            console.log("earn refused, as it should be");
        }
        vm.warp(q.maturity);
        (, uint256 i1) = oracle.current(asset);
        assertApproxEqAbs(book.settle(a), 100_000e6 * (i1 - i0) / i0, 2);
        if (e != type(uint256).max) book.settle(e);
        uint256 shares = vault.balanceOf(address(this));
        vault.requestWithdraw(shares);
        skip(1 days);
        uint256 out = vault.claimWithdraw(shares, 0);
        assertGt(out, 29_000e6);
        assertLe(vault.grossAssets(), 5);
    }

    /// The mainnet script itself, with the settings it will launch with.
    function test_mainnetLaunch() public {
        DeployMainnet d = new DeployMainnet();
        MorphoPool pool = new MorphoPool(Robinhood.MORPHO, Robinhood.MARKET);
        RateOracle oracle = new RateOracle(pool, 24 hours, 7);
        d.check(oracle);
        RateOracle other = new RateOracle(pool, 6 hours, 7);
        vm.expectRevert("not our oracle");
        d.check(other);
        vm.expectRevert("no readings yet");
        d.deploy(oracle, address(1), address(2));
        oracle.poke(Robinhood.USDG);
        (ParityBook book, ParityOrders orders, ParityTimelock lock) = d.deploy(oracle, address(1), address(2));
        assertEq(book.feeSink(), address(1));
        assertEq(book.governor(), address(lock));
        assertEq(lock.getMinDelay(), 48 hours);
        assertTrue(orders.isBook(address(book)));
        ParityVault vault = book.vault();
        vm.prank(address(Robinhood.MORPHO));
        IERC20(Robinhood.USDG).transfer(address(this), 60_000e6);
        IERC20(Robinhood.USDG).approve(address(book), type(uint256).max);
        IERC20(Robinhood.USDG).approve(address(vault), type(uint256).max);
        vault.deposit(20_000e6, address(this), 0);
        vm.expectRevert(RateOracle.NotReady.selector);
        book.quote(ParityBook.Kind.LOCK, 30 days, 5_000e6, 0);
        for (uint256 i; i < 9; ++i) {
            skip(1 days);
            oracle.poke(Robinhood.USDG);
        }
        for (uint256 k; k < 3; ++k) {
            ParityBook.Kind kind = ParityBook.Kind(k);
            skip(1); // Morpho was used this second
            (uint256 id, ParityBook.Quote memory q) =
                book.open(kind, 30 days, 5_000e6, k == 2 ? 0.08e18 : 0, k == 1 ? 0 : 1e18, type(uint256).max, 0, address(5));
            console.log(k == 0 ? "5,000 lock, bp a year:" : k == 1 ? "5,000 earn, bp a year:" : "5,000 cap at 8%, bp a year:", q.rate / 1e14);
            assertLe(book.closeValue(id), k == 1 ? 5_000e6 : q.cost);
        }
        skip(40 days);
        oracle.poke(Robinhood.USDG);
        for (uint256 id = 1; id < 4; ++id) {
            book.settle(id);
        }
        assertEq(book.reserved(), 0);
        assertGt(vault.convertToAssets(vault.balanceOf(address(this))), 20_000e6);
        assertGt(IERC20(Robinhood.USDG).balanceOf(address(1)), 0);
        _tokenComesLater(book, lock);
    }

    /// The token is launched after everything else. From then on fees go to the auction, which only gives them to who burns it.
    function _tokenComesLater(ParityBook book, ParityTimelock lock) internal {
        ParityToken token = new ParityToken(address(5));
        (BurnAuction auction, bytes memory data) = new DeployAuction().deploy(IERC20Metadata(address(token)));
        vm.prank(address(1));
        lock.schedule(address(book), 0, data, 0, 0, 48 hours);
        vm.expectRevert();
        lock.execute(address(book), 0, data, 0, 0);
        skip(48 hours);
        lock.execute(address(book), 0, data, 0, 0);
        assertEq(book.feeSink(), address(auction));
        book.oracle().poke(Robinhood.USDG);
        skip(1);
        book.open(ParityBook.Kind.LOCK, 30 days, 5_000e6, 0, 1e18, type(uint256).max, 0, address(5));
        uint256 pot = IERC20(Robinhood.USDG).balanceOf(address(auction));
        assertGt(pot, 0);
        skip(3 days);
        address[] memory list = new address[](1);
        list[0] = Robinhood.USDG;
        vm.startPrank(address(5));
        token.approve(address(auction), type(uint256).max);
        auction.buy(list, address(6), 0, type(uint256).max);
        vm.stopPrank();
        assertEq(IERC20(Robinhood.USDG).balanceOf(address(6)), pot);
    }
}
