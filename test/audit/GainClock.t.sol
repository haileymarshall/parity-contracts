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
contract GainClockProof is Test {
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

    /// GAIN_PERIOD says a gain from an early close reaches depositors within 7 days. Any outsider who closes a 10 USDC
    /// position once an hour restarts the clock for everything still pending, so most of it is still withheld.
    function test_gainReachesDepositorsWithinGainPeriod() public {
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        _settle();
        vm.startPrank(alice);
        (uint256 id,) = book.open(ParityBook.Kind.LOCK, 180 days, 500_000e6, 0, 10e18, type(uint256).max, 0, alice);
        book.close(id, 0);
        vm.stopPrank();
        uint256 gain0 = vault.pendingGain();
        uint256 eveStart = usd.balanceOf(eve);
        vm.startPrank(eve);
        for (uint256 i; i < 168; ++i) {
            skip(1 hours);
            (uint256 e,) = book.open(ParityBook.Kind.CAP, 7 days, 10e6, 0.15e18, 10e18, type(uint256).max, 0, eve);
            book.close(e, 0);
        }
        vm.stopPrank();
        emit log_named_uint("pending gain after alice's close", gain0);
        emit log_named_uint("pending gain 7 days later", vault.pendingGain());
        emit log_named_uint("total cost to eve", eveStart - usd.balanceOf(eve));
        // Everything from alice's close has vested; only eve's own few cents may still be pending.
        assertLe(vault.pendingGain(), gain0 / 100, "gain still withheld after GAIN_PERIOD");
    }
}
