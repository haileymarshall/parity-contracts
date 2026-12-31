// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ParityTimelock} from "src/ParityTimelock.sol";
import {ParityVault} from "src/ParityVault.sol";
import {Base} from "../Base.sol";
import {CatchUpTok, CatchUpPool} from "./CatchUp.t.sol";

/// Recording a long silence in parts writes the same midnights as recording it at once.
contract CatchUpInPartsTest is Test {
    CatchUpTok usdc;
    CatchUpPool pool;
    RateOracle oracle;
    uint256 first;

    function setUp() public {
        vm.warp(1_798_761_600 + 12 hours);
        usdc = new CatchUpTok("USDC");
        pool = new CatchUpPool(usdc);
        oracle = new RateOracle(pool, 24 hours, 7);
        oracle.poke(address(usdc));
        for (uint256 i; i < 9 * 4; ++i) {
            skip(6 hours);
            oracle.poke(address(usdc));
        }
        first = block.timestamp / 1 days + 1;
    }

    function _read() internal view returns (uint256[] memory f, uint256[] memory l) {
        uint256 n = block.timestamp / 1 days + 1 - first;
        (f, l) = (new uint256[](n), new uint256[](n));
        for (uint256 i; i < n; ++i) {
            (f[i], l[i]) = oracle.borrowIndexAt(address(usdc), first + i);
        }
    }

    function _same(uint256 parts) internal {
        uint256 snap = vm.snapshotState();
        (uint256[] memory f0, uint256[] memory l0) = _read(); // what the views promise before anyone records
        oracle.poke(address(usdc));
        (uint256[] memory f1, uint256[] memory l1) = _read();
        vm.revertToState(snap);
        for (uint256 i; i < parts; ++i) {
            oracle.catchUp(address(usdc));
        }
        (uint256[] memory f2, uint256[] memory l2) = _read(); // part of the way
        oracle.poke(address(usdc));
        (uint256[] memory f3, uint256[] memory l3) = _read();
        for (uint256 i; i < f0.length; ++i) {
            assertEq(f0[i], f1[i]);
            assertEq(l0[i], l1[i]);
            assertApproxEqAbs(f2[i], f1[i], 5);
            assertApproxEqAbs(l2[i], l1[i], 5);
            assertApproxEqAbs(f3[i], f1[i], 5);
            assertApproxEqAbs(l3[i], l1[i], 5);
        }
    }

    function test_partsWriteTheSameWhenTheRateRose() public {
        pool.set(0.15e18, 0.1e18);
        skip(330 days + 9 hours);
        _same(3);
    }

    function test_partsWriteTheSameWhenTheRateFell() public {
        pool.set(0.01e18, 0.005e18);
        skip(230 days + 3 hours);
        _same(2);
    }

    /// The silence goes on after a part of it was recorded, at another rate. Nothing recorded ever steps back.
    function testFuzz_midnightsNeverStepBack(uint256 r1, uint256 r2, uint256 r3, uint256 d1, uint256 d2) public {
        pool.set(bound(r1, 0, 0.6e18), 0);
        skip(bound(d1, 101 days, 260 days));
        oracle.catchUp(address(usdc));
        pool.set(bound(r2, 0, 0.6e18), 0);
        skip(bound(d2, 0, 150 days));
        try oracle.catchUp(address(usdc)) {} catch {}
        oracle.poke(address(usdc));
        // The next silence starts from fresh readings.
        pool.set(bound(r3, 0, 0.6e18), 0);
        skip(2 days);
        oracle.poke(address(usdc));
        (uint256[] memory f, uint256[] memory l) = _read();
        for (uint256 i; i < f.length; ++i) {
            assertLe(f[i], l[i]);
            if (i != 0) assertGe(l[i], l[i - 1]);
        }
    }
}

contract RenewTest is Base {
    function setUp() public {
        deployLocal();
        lpDeposit(100_000e6);
    }

    function test_renewingKeepsTheSharesAndStartsTheDayAgain() public {
        uint256 shares = vault.balanceOf(lp);
        vm.startPrank(lp);
        vm.expectRevert(ParityVault.ZeroAmount.selector);
        vault.requestWithdraw(0); // nothing to renew
        vault.requestWithdraw(shares);
        (,, uint128 old) = vault.requests(lp);
        skip(3 days + 1);
        vm.expectRevert(ParityVault.TooLate.selector);
        vault.claimWithdraw(shares, 0);
        vault.requestWithdraw(0);
        (uint128 s, uint40 readyAt, uint128 stillOld) = vault.requests(lp);
        assertEq(s, shares);
        assertEq(stillOld, old);
        assertEq(readyAt, block.timestamp + 1 days);
        vm.expectRevert(ParityVault.NotReadyYet.selector);
        vault.claimWithdraw(shares, 0);
        skip(1 days);
        assertGt(vault.claimWithdraw(shares, 0), 99_000e6);
        vm.expectRevert(ParityVault.ZeroAmount.selector);
        vault.requestWithdraw(0);
        vm.stopPrank();
    }
}

contract AnnounceTest is Test {
    function test_noChangeIsAnnouncedPastMost() public {
        ParityTimelock lock = new ParityTimelock(address(this));
        address[] memory to = new address[](1);
        uint256[] memory value = new uint256[](1);
        bytes[] memory data = new bytes[](1);
        uint256 most = lock.MOST();
        vm.expectRevert(ParityTimelock.TooFarAhead.selector);
        lock.scheduleBatch(to, value, data, 0, 0, most + 1);
        vm.expectRevert(ParityTimelock.TooFarAhead.selector);
        lock.schedule(address(1), 0, "", 0, 0, most + 1);
        lock.schedule(address(1), 0, "", 0, 0, most);
        lock.scheduleBatch(to, value, data, 0, 0, most);
    }
}
