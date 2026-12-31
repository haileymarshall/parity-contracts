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

/// The bound on a late midnight is "the rate before the silence", but that rate is read from a single hour.
contract LateMidnight is Test {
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


    function _late(uint256 lastHour) internal returns (uint256 onTime, uint256 late) {
        dep(lp, 250_000e6);
        _hold(0.04e18, 0.06e18, 30 days); // the deposit is not fresh, whatever a fix asks of fresh deposits
        (uint256 id, ParityBook.Quote memory q) = op(alice, LOCK, 7 days, 500_000e6, 0);
        _hold(0.04e18, 0.06e18, q.maturity - 3 days - 1 hours - vm.getBlockTimestamp());
        _run(0.04e18, lastHour, 1 hours);
        book.roll(); // last reading, three days before maturity
        _run(0.04e18, 0.06e18, 3 days);
        uint256 snap = vm.snapshotState();
        onTime = book.settle(id);
        vm.revertToState(snap);
        _run(0.2e18, 0.6e18, 3 days); // 60% for three days AFTER maturity
        late = book.settle(id);
        console2.log("last hour's rate                    ", lastHour);
        console2.log("paid at maturity / three days late  ", onTime, late);
    }
    function test_control_flatRate() public {
        (uint256 onTime, uint256 late) = _late(0.06e18);
        assertLe(late, onTime * 125 / 100);
    }
    function test_oneHighHourLiftsTheBound() public {
        (uint256 onTime, uint256 late) = _late(0.6e18);
        assertLe(late, onTime * 125 / 100, "holder is paid for interest charged after maturity");
    }
}
