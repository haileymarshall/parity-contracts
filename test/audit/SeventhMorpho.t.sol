// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RealMorpho} from "../morpho/RealMorpho.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Robinhood} from "../../script/DeployMainnet.s.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {ParityVault} from "../../src/ParityVault.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";

/// @dev Findings of the seventh audit, on Morpho's own bytecode with the settings of the launch script.
contract SeventhMorphoTest is RealMorpho {
    function setUp() public {
        deployMarket();
        oracle = new RateOracle(pool, 24 hours, 7);
        book = new ParityBook(
            IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 250_000e6, gov, guard, sink, IRenderer(new PositionRenderer()), Robinhood.settings()
        );
        vault = book.vault();
        oracle.poke(address(usd));
        address[3] memory who = [lp, alice, bob];
        for (uint256 i; i < 3; ++i) {
            fund(who[i], 5_000_000e6);
        }
    }

    function _hours(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        book.roll();
    }

    /// Whoever backs a fixed deposit can leave first. What COVER then keeps from the others is a tenth of `maxDeposit`, no more.
    function test_whoStaysBehindAFixedDepositCanStillTakeMost() public {
        vm.prank(lp);
        vault.deposit(30_000e6, lp, 0);
        vm.prank(alice);
        vault.deposit(95_000e6, alice, 0);
        _hours(9 * 24);
        openAs(alice, EARN, 180 days, 100_000e6, 0);
        skip(1);
        vm.prank(alice);
        vm.expectRevert(ParityBook.MarketFull.selector);
        book.open(EARN, 180 days, 10e6, 0, 0, type(uint256).max, 0, alice);
        uint256 a = vault.balanceOf(alice);
        vm.prank(alice);
        vault.requestWithdraw(a);
        uint256 part = vault.balanceOf(lp) / 2;
        vm.prank(lp);
        vault.requestWithdraw(part);
        _hours(24);
        vm.prank(alice);
        vault.claimWithdraw(a, 0);
        assertGt(vault.maxWithdrawable(), 15_000e6);
        uint256 half = vault.balanceOf(address(vault));
        vm.prank(lp);
        vault.claimWithdraw(half, 0);
    }

    /// Morpho writes off a loan while a gain is still being shared out, and the loss eats into that gain. Nobody pays for it.
    function _gainThenLoss(uint256 loss) internal {
        vm.prank(lp);
        vault.deposit(100_000e6, lp, 0);
        _hours(9 * 24);
        (uint256 id,) = openAs(alice, LOCK, 90 days, 400_000e6, 0);
        _hours(1);
        vm.prank(alice);
        book.close(id, 0);
        assertGt(vault.pendingGain(), 500e6);
        assertEq(book.reserved(), 0);
        uint256 gross = vault.grossAssets();
        vm.mockCall(address(pool), abi.encodeCall(pool.balanceOf, (address(vault))), abi.encode(gross - loss));
    }

    function test_aNewcomerPaysForNoLostGain() public {
        uint256 snap = vm.snapshotState();
        _gainThenLoss(0);
        uint256 gross = vault.grossAssets();
        uint256 pending = vault.pendingGain();
        assertApproxEqAbs(vault.convertToShares(1e6), 1e6 * (vault.totalSupply() + 1e6) / (gross + 1), 1);
        vm.clearMockedCalls();
        vm.revertToState(snap);
        _gainThenLoss(gross - pending / 2); // half the pending gain is all that is left
        assertEq(vault.totalAssets(), 0);
        uint256 shares = vault.convertToShares(10_000e6);
        uint256 supply = vault.totalSupply();
        // What the shares are worth once everything is shared out, with the newcomer's money in.
        assertApproxEqRel(shares * (pending / 2 + 10_000e6) / (supply + shares), 10_000e6, 1e12);
    }

    function test_aLeaverTakesNoLostGain() public {
        uint256 snap = vm.snapshotState();
        _gainThenLoss(0);
        uint256 gross = vault.grossAssets();
        vm.clearMockedCalls();
        vm.revertToState(snap);
        vm.prank(bob);
        vault.deposit(100_000e6, bob, 0);
        _gainThenLoss(0);
        vm.clearMockedCalls();
        uint256 s = vault.balanceOf(bob);
        vm.prank(bob);
        vault.requestWithdraw(s);
        skip(1 days);
        uint256 left = vault.pendingGain() / 2;
        // The pool says less is there, and the vault's shares in it are cut to match.
        vm.mockCall(address(pool), abi.encodeCall(pool.balanceOf, (address(vault))), abi.encode(left));
        vm.prank(bob);
        uint256 got = vault.claimWithdraw(s, 0);
        assertLe(got, left * s / (s + vault.balanceOf(lp)) + 2);
        assertGt(gross, 0);
    }
}
