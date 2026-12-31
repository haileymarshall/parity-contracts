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

/// One LOCK above its ceiling makes liabilities() too high until its day is rolled. The share price then steps up
/// in one block, and whoever deposited a second earlier owns part of the step.
contract CeilingJumpTest is Test {
    TestPool lender;
    TestStable usd;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    uint256 supplyX;
    uint256 borrowX;

    function setUp() public {
        vm.warp(1_798_600_000);
        lender = new TestPool();
        usd = new TestStable("Test USD", "tUSD", address(lender));
        address a = lender.list(address(usd), 0.04e18, 0.06e18, 0, 0);
        oracle = new RateOracle(lender, 24 hours, 7); // as DeployOracle
        // Mainnet settings and DEPOSIT_CAP from script/DeployMainnet.s.sol
        ParityBook.Params memory p = ParityBook.Params({
            width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18,
            maxEarn: 0.045e18, minBorrow: 0.06e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6
        });
        book = new ParityBook(
            IERC20Metadata(address(usd)), IERC20(a), oracle, 250_000e6, makeAddr("gov"), makeAddr("guard"), makeAddr("sink"),
            IRenderer(new PositionRenderer()), p
        );
        vault = book.vault();
        oracle.poke(address(usd));
        (supplyX, borrowX) = oracle.current(address(usd));
        address[4] memory who = [lp, alice, bob, carol];
        for (uint256 i; i < 4; ++i) {
            usd.mint(who[i], 1_000_000e6);
            vm.startPrank(who[i]);
            usd.approve(address(book), type(uint256).max);
            usd.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        _hold(0.04e18, 0.06e18, 9 days); // a week of history at 4% / 6%
    }

    /// Hold Morpho's supply and borrow rates for `time`, with a reading every hour.
    function _hold(uint256 s, uint256 b, uint256 time) internal {
        ILendingPool.ReserveData memory d = lender.getReserveData(address(usd));
        d.currentLiquidityRate = uint128(s * 1e9);
        d.currentVariableBorrowRate = uint128(b * 1e9);
        vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveData, (address(usd))), abi.encode(d));
        for (uint256 done; done < time;) {
            uint256 step = time - done < 1 hours ? time - done : 1 hours;
            skip(step);
            done += step;
            supplyX += supplyX * s / 1e18 * step / 365 days;
            borrowX += borrowX * b / 1e18 * step / 365 days;
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedIncome, (address(usd))), abi.encode(supplyX));
            vm.mockCall(address(lender), abi.encodeCall(ILendingPool.getReserveNormalizedVariableDebt, (address(usd))), abi.encode(borrowX));
            book.roll();
        }
    }

    function test_sharePriceStepsUpAtMidnightForALateDepositor() public {
        vm.prank(lp);
        vault.deposit(100_000e6, lp, 0);
        _hold(0.04e18, 0.06e18, 8 days); // let the money settle

        // A: 7 days, will run above its ceiling. B: 180 days, has headroom to spare.
        vm.prank(alice);
        (uint256 a, ParityBook.Quote memory qa) = book.open(ParityBook.Kind.LOCK, 7 days, 400_000e6, 0, 1e18, type(uint256).max, 0, alice);
        vm.prank(bob);
        (, ParityBook.Quote memory qb) = book.open(ParityBook.Kind.LOCK, 180 days, 100_000e6, 0, 1e18, type(uint256).max, 0, bob);
        console2.log("A cost / ceiling", qa.cost, qa.maxPayout);
        console2.log("B cost / ceiling", qb.cost, qb.maxPayout);

        // Morpho charges 40% until one second before A's midnight.
        _hold(0.3e18, 0.4e18, qa.maturity - block.timestamp - 1);
        ParityBook.Position memory pa = book.position(a);
        (, uint256 index) = oracle.current(address(usd));
        uint256 accruedA = uint256(pa.notional) * (index - pa.startIndex) / pa.startIndex;
        console2.log("A accrued / can ever be paid", accruedA, pa.maxPayout);

        // Carol deposits one second before midnight and asks to leave.
        vm.startPrank(carol);
        uint256 shares = vault.deposit(140_000e6, carol, 0);
        vault.requestWithdraw(shares);
        vm.stopPrank();

        uint256 before = vault.totalAssets();
        uint256 owedBefore = book.liabilities();
        _hold(0.3e18, 0.4e18, 1); // midnight: roll() freezes A's day
        uint256 afterRoll = vault.totalAssets();
        console2.log("liabilities before / after roll", owedBefore, book.liabilities());
        console2.log("totalAssets before / after roll", before, afterRoll);

        _hold(0.3e18, 0.4e18, 1 days);
        vm.prank(carol);
        uint256 out = vault.claimWithdraw(shares, 0);
        console2.log("carol paid in / took out", uint256(140_000e6), out);

        // Nothing was traded or paid in that second: depositors' money must not move by more than a second of interest.
        assertLe(afterRoll, before + 1e6, "share price stepped up at the roll");
    }
}
