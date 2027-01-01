// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.sol";
import {ParityBook} from "../src/ParityBook.sol";

/// @dev Random people doing random things in random order, for months.
contract InvariantTest is Base {
    uint256[] ids;
    uint256 public opens;
    uint256 public settles;

    function setUp() public virtual {
        deployLocal();
        lpDeposit(2_000_000e6);
        targetContract(address(this));
        bytes4[] memory s = new bytes4[](8);
        s[0] = this.doOpen.selector;
        s[1] = this.doClose.selector;
        s[2] = this.doSettle.selector;
        s[3] = this.doWarp.selector;
        s[4] = this.doDeposit.selector;
        s[5] = this.doRequest.selector;
        s[6] = this.doClaim.selector;
        s[7] = this.doStay.selector;
        targetSelector(FuzzSelector(address(this), s));
    }

    function doOpen(uint8 k, uint8 t, uint256 n, uint256 strike) public {
        ParityBook.Kind kind = ParityBook.Kind(k % 3);
        uint256[4] memory terms = [uint256(7 days), 30 days, 90 days, 180 days];
        n = bound(n, 10e6, 3_000_000e6);
        strike = kind == CAP ? book.strikeAt(strike % 5) : 0;
        if (oracle.frozen(address(usd))) skip(1);
        vm.prank(alice);
        try book.open(kind, terms[t % 4], n, strike, kind == EARN ? 0 : 10e18, type(uint256).max, 0, alice) returns (uint256 id, ParityBook.Quote memory) {
            ids.push(id);
            ++opens;
        } catch {}
    }

    function doClose(uint256 i) public {
        if (ids.length == 0) return;
        i %= ids.length;
        if (book.position(ids[i]).maturity <= block.timestamp) return;
        vm.prank(alice);
        book.close(ids[i], 0); // must never revert
        _drop(i);
    }

    function doSettle(uint256 i) public {
        if (ids.length == 0) return;
        i %= ids.length;
        if (book.position(ids[i]).maturity > block.timestamp) return;
        uint256 due = book.settleValue(ids[i]);
        uint256 before = _held(alice);
        book.settle(ids[i]);
        assertApproxEqAbs(_held(alice) - before, due, _slack()); // the preview is the payout
        _drop(i);
        ++settles;
    }

    function doWarp(uint256 dt) public {
        skip(bound(dt, 10 minutes, 12 days));
        oracle.poke(address(usd));
        skip(7 hours);
    }

    function doDeposit(uint256 a) public {
        a = bound(a, 1e6, 500_000e6);
        vm.prank(bob);
        try vault.deposit(a, bob, 0) {} catch {}
    }

    function doRequest(uint256 s) public {
        uint256 have = vault.balanceOf(bob);
        if (have == 0) return;
        vm.prank(bob);
        vault.requestWithdraw(bound(s, 1, have));
    }

    function doStay(uint256 s) public {
        (uint128 have, uint40 at,) = vault.requests(bob);
        vm.startPrank(bob);
        if (s % 2 == 0 && have != 0 && at <= block.timestamp) vault.cancelWithdraw();
        else vault.transfer(lp, bound(s, 0, vault.balanceOf(bob)));
        vm.stopPrank();
    }

    function doClaim(uint256 s) public {
        (uint128 have, uint40 at,) = vault.requests(bob);
        if (have == 0 || at > block.timestamp) return;
        vm.prank(bob);
        try vault.claimWithdraw(bound(s, 1, have), 0) {} catch {}
    }

    function _held(address who) internal view virtual returns (uint256) {
        return usd.balanceOf(who);
    }

    function _slack() internal pure virtual returns (uint256) {
        return 0;
    }

    function _drop(uint256 i) internal {
        ids[i] = ids[ids.length - 1];
        ids.pop();
    }

    /// The money for the largest possible payout of every open position is always there.
    function invariant_everyPayoutIsCovered() public view {
        assertGe(vault.grossAssets() + 200, book.reserved());
    }

    /// What new positions count on is never more than what depositors own, and never gets stuck.
    function invariant_backingIsReal() public view {
        assertLe(vault.backing(), vault.totalAssets());
    }

    /// reserved is exactly what the open positions add up to.
    function invariant_reservedAddsUp() public view {
        uint256 sum;
        for (uint256 i; i < ids.length; ++i) {
            ParityBook.Position memory p = book.position(ids[i]);
            sum += uint256(p.maxPayout) + p.fee;
        }
        assertEq(sum, book.reserved());
    }

    /// Nobody is ever owed more than was set aside for them.
    function invariant_owedStaysWithinReserves() public {
        book.roll();
        assertLe(book.liabilities(), book.reserved() + 200);
    }

    /// Once everyone has left, nothing is still owed and depositors own all that remains.
    function invariant_booksCloseClean() public {
        uint256 snap = vm.snapshotState();
        skip(200 days);
        while (ids.length != 0) {
            book.settle(ids[ids.length - 1]);
            ids.pop();
        }
        assertEq(book.reserved(), 0);
        assertEq(book.atRisk(), 0);
        assertEq(book.frozenTotal(), 0);
        assertEq(book.liabilities(), 0);
        vm.revertToState(snap);
    }
}
