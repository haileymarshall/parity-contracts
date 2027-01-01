// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ILendingPool} from "src/interfaces/ILendingPool.sol";

/// @dev A pool whose indexes the test sets. The oracle reads nothing else.
contract SetPool is ILendingPool {
    uint256 public s = 1e27;
    uint256 public b;

    function set(uint256 b_) external {
        b = b_;
    }

    function supply(address, uint256, address, uint16) external {}

    function withdraw(address, uint256 amount, address) external pure returns (uint256) {
        return amount;
    }

    function getReserveNormalizedIncome(address) external view returns (uint256) {
        return s;
    }

    function getReserveNormalizedVariableDebt(address) external view returns (uint256) {
        return b;
    }

    function getReserveData(address) external view returns (ReserveData memory d) {
        d.liquidityIndex = uint128(s);
        d.variableBorrowIndex = uint128(b);
    }
}

/// The pace before a silence is stored as uint128(index a second * 1e18). At a borrow index of 2e27 growing by 537.7% a year
/// (Morpho's rate model charges up to about 604% at full utilisation) that is 3.41e38, above 2^128 - 1 = 3.4028e38.
contract PaceTruncationTest is Test {
    address constant USD = address(0xA11CE);
    uint256 constant MIDNIGHT = 20819 days; // 1_798_761_600
    uint256 constant START = 2e27;
    uint256 constant PER_SECOND = 3.41e20; // index a second: 3.41e20 / 2e27 * 365 days = 537.7% a year

    function test_cautiousMidnightKeepsThePaceBeforeTheSilence() public {
        SetPool pool = new SetPool();
        RateOracle oracle = new RateOracle(pool, 24 hours, 7);

        // 25 hourly readings at a steady pace, the last one six hours before midnight.
        vm.warp(MIDNIGHT - 30 hours);
        uint256 index = START;
        pool.set(index);
        oracle.poke(USD);
        for (uint256 i; i < 24; ++i) {
            skip(1 hours);
            index += PER_SECOND * 1 hours;
            pool.set(index);
            oracle.poke(USD);
        }
        uint256 last = index;
        assertEq(block.timestamp, MIDNIGHT - 6 hours);
        assertEq(oracle.lastObservation(USD).borrowIndex, last);

        // Nobody calls for 13 hours. The index goes on at exactly the same pace, so the midnight is seven hours old: late.
        skip(13 hours);
        pool.set(last + PER_SECOND * 13 hours);
        (uint256 fixed_, uint256 line) = oracle.borrowIndexAt(USD, MIDNIGHT / 1 days);

        // The rate did not change, so "never above what the rate before the silence would have given" is the line itself.
        assertEq(line - last, PER_SECOND * 6 hours, "line");
        emit log_named_uint("growth on the line, six hours      ", line - last);
        emit log_named_uint("growth fixed for that midnight     ", fixed_ - last);
        emit log_named_uint("yearly rate on the line, WAD       ", (line - last) * 1e18 / last * 365 days / 6 hours);
        emit log_named_uint("yearly rate fixed, WAD             ", (fixed_ - last) * 1e18 / last * 365 days / 6 hours);
        assertGe(fixed_ - last, (line - last) * 99 / 100, "midnight fixed far below the pace before the silence");
    }
}
