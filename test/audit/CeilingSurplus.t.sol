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

/// Liabilities stop at the SUM of ceilings, payouts at each position's OWN ceiling. The surplus is hidden from the share price
/// until the roll (different days) or until the last settle (same day), so a deposit made before that takes part of it.
contract CeilingSurplus is Test {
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


    function _stay(uint256 s) internal returns (uint256 out) {
        _hold(0.04e18, 0.06e18, 8 days); // longer than GAIN_PERIOD
        out = vault.convertToAssets(s); // exactly what claimWithdraw pays
    }

    function test_depositJustBeforeTheRoll() public {
        uint256 l = dep(lp, 100_000e6);
        _hold(0.04e18, 0.06e18, 30 days); // the deposit is not fresh, whatever a fix asks of fresh deposits
        (, ParityBook.Quote memory q) = op(alice, LOCK, 7 days, 400_000e6, 0);
        op(bob, LOCK, 180 days, 100_000e6, 0);
        _hold(0.3e18, 0.4e18, q.maturity - vm.getBlockTimestamp() - 1);
        console2.log("totalAssets, pendingGain 1s before midnight", vault.totalAssets(), vault.pendingGain());
        uint256 snap = vm.snapshotState();
        uint256 early = _stay(dep(carol, 140_000e6));
        uint256 lpEarly = vault.convertToAssets(l);
        vm.revertToState(snap);
        _hold(0.04e18, 0.06e18, 2);
        console2.log("pendingGain made by the roll               ", vault.pendingGain());
        uint256 late = _stay(dep(carol, 140_000e6));
        uint256 lpLate = vault.convertToAssets(l);
        console2.log("carol has: deposit 1s before / 1s after   ", early, late);
        console2.log("lp left with: 1s before / 1s after         ", lpEarly, lpLate);
        assertApproxEqAbs(early, late, 5e6, "deposit before the roll took part of the surplus");
    }

    function test_depositBeforeTheLastSettle() public {
        uint256 l = dep(lp, 100_000e6);
        _hold(0.04e18, 0.06e18, 30 days); // the deposit is not fresh, whatever a fix asks of fresh deposits
        (uint256 b, ParityBook.Quote memory q) = op(bob, LOCK, 30 days, 250_000e6, 0);
        _hold(0.04e18, 0.06e18, q.maturity - 7 days - vm.getBlockTimestamp() - 1 hours);
        (uint256 a,) = op(alice, LOCK, 7 days, 250_000e6, 0);
        _hold(0.3e18, 0.4e18, q.maturity - vm.getBlockTimestamp());
        _hold(0.04e18, 0.06e18, 1);
        console2.log("frozen / what the day can pay              ", book.frozenTotal(), book.settleValue(a) + book.settleValue(b));
        uint256 snap = vm.snapshotState();
        uint256 s = dep(carol, 140_000e6);
        book.settle(a); book.settle(b);
        uint256 early = _stay(s);
        uint256 lpEarly = vault.convertToAssets(l);
        vm.revertToState(snap);
        _run(0.04e18, 0.06e18, 0); // mocked indexes are not part of the snapshot: put them back too
        book.settle(a); book.settle(b);
        uint256 late = _stay(dep(carol, 140_000e6));
        uint256 lpLate = vault.convertToAssets(l);
        console2.log("carol has: deposit before / after settles ", early, late);
        console2.log("lp left with: before / after               ", lpEarly, lpLate);
        assertApproxEqAbs(early, late, 5e6, "deposit before the last settle took part of the surplus");
    }
}
