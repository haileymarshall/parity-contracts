// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ILendingPool} from "./interfaces/ILendingPool.sol";
import {RateMath} from "./libraries/RateMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Reads Morpho's own interest indexes and turns them into rates. No owner, no keeper key, no price feed.
/// @dev The floating rate Parity settles against is the growth of these indexes, nothing else.
contract RateOracle {
    struct Observation {
        uint40 time;
        uint104 supplyIndex;
        uint104 borrowIndex;
    }

    struct Indexes {
        uint128 supply;
        uint128 borrow;
    }

    /// @dev What the borrow index would be at the last reading, and how fast it grew, had the rate stayed as it was before a
    ///      silence.
    struct Pace {
        uint256 index;
        uint256 growth; // index a second, in WAD
    }


    uint256 internal constant RAY = 1e27;
    uint256 internal constant SLOTS = 128;
    uint256 public constant SPACING_DIVISOR = 24;

    ILendingPool public immutable pool;
    /// @notice Length of the time-averaged rate.
    uint256 public immutable window;
    /// @notice How many days the slow average reaches back. Nothing opens until that much history exists. Zero turns it
    ///         off, for test networks only.
    uint256 public immutable anchorDays;
    /// @notice A midnight first recorded later than this after the fact is fixed cautiously: see `_at`.
    uint256 public constant LATE = 6 hours;
    /// @notice `poke` handles at most about this many missed days in one call; `catchUp` works through more.
    uint256 public constant MAX_DAYS = 100;

    mapping(address asset => Observation[SLOTS]) internal _ring;
    mapping(address asset => uint256) public count;
    /// @notice Indexes at 00:00 UTC of a day number, fixed for ever once written. Every position settles on these.
    mapping(address asset => mapping(uint256 day => Indexes)) public midnight;
    /// @dev Only for midnights that were fixed cautiously: where the straight line put the borrow index. A step to a later day
    ///      starts from here, so being careful about one day takes nothing from the days after it.
    mapping(address asset => mapping(uint256 day => uint256)) internal _line;
    /// @dev Only while `catchUp` is part of the way through a silence: the pace before it, so that the later days are fixed just
    ///      as one `poke` would have fixed them.
    mapping(address asset => Pace) internal _pace;
    /// @dev What Morpho's supply index is multiplied by, in RAY; zero means one. Goes up when that index falls, by as much as it
    ///      fell, so that the supply rate can be read again right after a loan was written off. There is none for the borrow index,
    ///      because payouts follow that one: while nothing is borrowed anyone can push it down and back up for nothing.
    mapping(address asset => uint256) internal _lift;

    event Observed(address indexed asset, uint256 supplyIndex, uint256 borrowIndex);

    error NotReady();

    constructor(ILendingPool pool_, uint256 window_, uint256 anchorDays_) {
        pool = pool_;
        window = window_;
        anchorDays = anchorDays_;
    }

    /// @notice Record the indexes. Anyone may call; it only writes when enough time has passed or a day has ended.
    function poke(address asset) public returns (uint256 supplyIndex, uint256 borrowIndex) {
        (supplyIndex, borrowIndex) = _read(asset);
        uint256 n = count[asset];
        if (n != 0) {
            Observation memory last = _ring[asset][(n - 1) % SLOTS];
            if (last.time == block.timestamp) return (supplyIndex, borrowIndex);
            uint256 today = block.timestamp / 1 days;
            uint256 day = last.time / 1 days + 1;
            if (day > today && block.timestamp < last.time + window / SPACING_DIVISOR) return (supplyIndex, borrowIndex);
            if (day <= today) {
                Pace memory before = _before(asset, n, last);
                for (; day <= today; ++day) {
                    _record(asset, last, before, day, supplyIndex, borrowIndex);
                }
            }
            delete _pace[asset];
        }
        _ring[asset][n % SLOTS] = Observation(uint40(block.timestamp), uint104(supplyIndex), uint104(borrowIndex));
        count[asset] = n + 1;
        emit Observed(asset, supplyIndex, borrowIndex);
    }

    /// @notice After a very long silence, record the oldest `MAX_DAYS` missed midnights, so that catching up never needs
    ///         more gas than one transaction may use. Call until it reverts, then `poke` works again.
    function catchUp(address asset) external {
        uint256 n = count[asset];
        if (n == 0) revert NotReady();
        Observation memory last = _ring[asset][(n - 1) % SLOTS];
        uint256 day = last.time / 1 days + 1;
        uint256 to = day + MAX_DAYS;
        if (to > block.timestamp / 1 days) revert NotReady();
        (uint256 s, uint256 b) = _read(asset);
        Pace memory before = _before(asset, n, last);
        Indexes memory x;
        uint256 line;
        for (; day <= to; ++day) {
            (x, line) = _record(asset, last, before, day, s, b);
        }
        // The days still to come go on from the straight line. Only the cautious limit remembers the time before the silence.
        _ring[asset][n % SLOTS] = Observation(uint40(to * 1 days), uint104(x.supply), uint104(line));
        count[asset] = n + 1;
        if (block.timestamp - to * 1 days > LATE) {
            before.index += before.growth * (to * 1 days - last.time) / RateMath.WAD;
            _pace[asset] = before;
        } else {
            delete _pace[asset];
        }
        emit Observed(asset, x.supply, line);
    }

    function _record(address asset, Observation memory last, Pace memory before, uint256 day, uint256 s, uint256 b)
        internal
        returns (Indexes memory x, uint256 line)
    {
        (x, line) = _at(last, before, day, s, b);
        midnight[asset][day] = x;
        if (line != x.borrow) _line[asset][day] = line;
    }

    /// @dev Indexes at a midnight between the last reading and now: on a straight line between the two. When that
    ///      midnight is long past, the line also carries interest charged after it, and a holder could wait to see whether
    ///      that helps them. So the borrow index then grows no faster than it did before the silence. Anyone can avoid this by
    ///      recording a midnight within `LATE`.
    function _at(Observation memory last, Pace memory before, uint256 day, uint256 s, uint256 b)
        internal
        view
        returns (Indexes memory x, uint256 line)
    {
        uint256 dt = day * 1 days - last.time;
        uint256 span = block.timestamp - last.time;
        x.supply = uint128(last.supplyIndex + (s - last.supplyIndex) * dt / span);
        line = last.borrowIndex + (b - last.borrowIndex) * dt / span;
        x.borrow = uint128(line);
        if (span - dt > LATE) {
            uint256 cautious = before.index + before.growth * dt / RateMath.WAD;
            if (cautious < line) x.borrow = uint128(cautious);
        }
    }

    function _before(address asset, uint256 n, Observation memory last) internal view returns (Pace memory before) {
        before = _pace[asset];
        if (before.index == 0) before = Pace(last.borrowIndex, _growth(asset, n));
    }

    /// @dev How fast the borrow index grew before reading number `n`, over at least `window`, so that one high or low hour
    ///      changes little: index a second, in WAD.
    function _growth(address asset, uint256 n) internal view returns (uint256) {
        Observation memory last = _ring[asset][(n - 1) % SLOTS];
        for (uint256 i = n - 1; i != 0 && i + SLOTS > n; --i) {
            Observation memory o = _ring[asset][(i - 1) % SLOTS];
            if (last.time - o.time >= window) return uint256(last.borrowIndex - o.borrowIndex) * RateMath.WAD / (last.time - o.time);
        }
        return type(uint128).max; // no history to compare with
    }

    /// @notice Borrow index at 00:00 UTC of a day that has begun. If nobody has recorded that day yet, this is exactly
    ///         what recording it now would write.
    /// @return fixed_ What positions that end then settle on.
    /// @return line   Where to go on counting from for later days: the same, or higher when `fixed_` was set cautiously.
    function borrowIndexAt(address asset, uint256 day) external view returns (uint256 fixed_, uint256 line) {
        Indexes memory x;
        (x, line) = _indexesAt(asset, day);
        return (x.borrow, line);
    }

    function _indexesAt(address asset, uint256 day) internal view returns (Indexes memory x, uint256 line) {
        x = midnight[asset][day];
        if (x.borrow != 0) {
            line = _line[asset][day];
            return (x, line == 0 ? x.borrow : line);
        }
        uint256 n = count[asset];
        if (n == 0 || day > block.timestamp / 1 days) revert NotReady();
        Observation memory last = _ring[asset][(n - 1) % SLOTS];
        if (day * 1 days <= last.time) revert NotReady();
        (uint256 s, uint256 b) = current(asset);
        return _at(last, _before(asset, n, last), day, s, b);
    }

    /// @notice The indexes now, never below the last reading. Morpho's supply index falls when it writes off a loan, rounding can take
    ///         a hair off the borrow index, and that one starts again from one when every loan has been paid back. A rate below
    ///         zero means nothing here, and must not stop anyone from closing or withdrawing. So a fall counts as standing still.
    ///         The borrow index then waits until Morpho's has passed its old height. The supply index goes on growing from the first
    ///         `poke` after the fall. What the vault's money is worth does not come from here, so a loss shows there at once.
    function current(address asset) public view returns (uint256 supplyIndex, uint256 borrowIndex) {
        (supplyIndex, borrowIndex,) = _lifted(asset);
    }

    function _lifted(address asset) internal view returns (uint256 s, uint256 b, uint256 lift) {
        lift = _lift[asset];
        if (lift == 0) lift = RAY;
        uint256 raw = pool.getReserveNormalizedIncome(asset);
        // Readings are kept in 104 bits. An index that reaches that, 20,000 times where it began, stands still from there.
        s = Math.min(Math.mulDiv(raw, lift, RAY), type(uint104).max);
        b = Math.min(pool.getReserveNormalizedVariableDebt(asset), type(uint104).max);
        uint256 n = count[asset];
        if (n == 0) return (s, b, lift);
        Observation memory last = _ring[asset][(n - 1) % SLOTS];
        if (b < last.borrowIndex) b = last.borrowIndex;
        if (s < last.supplyIndex) {
            s = last.supplyIndex;
            lift = Math.mulDiv(s, RAY, Math.max(raw, 1), Math.Rounding.Ceil);
        }
    }

    /// @dev `current`, and remember a fall.
    function _read(address asset) internal returns (uint256 s, uint256 b) {
        uint256 lift;
        (s, b, lift) = _lifted(asset);
        if (lift != RAY && lift != _lift[asset]) _lift[asset] = lift;
    }

    /// @notice Time-averaged yearly rates over at least `window`. After a quiet spell it reaches back to the last reading
    ///         before it, however old: a longer average is harder to push, and nobody is kept from closing.
    function average(address asset) public view returns (bool ready, uint256 supplyRate, uint256 borrowRate) {
        return _since(asset, window);
    }

    /// @dev Yearly rates since the newest reading that is at least `least` old.
    function _since(address asset, uint256 least) internal view returns (bool ready, uint256 supplyRate, uint256 borrowRate) {
        uint256 n = count[asset];
        uint256 oldest = n > SLOTS ? n - SLOTS : 0;
        (uint256 s, uint256 b) = current(asset);
        for (uint256 i = n; i > oldest; --i) {
            Observation memory o = _ring[asset][(i - 1) % SLOTS];
            uint256 age = block.timestamp - o.time;
            if (age < least) continue;
            supplyRate = (s - o.supplyIndex) * RateMath.WAD / o.supplyIndex * RateMath.YEAR / age;
            borrowRate = (b - o.borrowIndex) * RateMath.WAD / o.borrowIndex * RateMath.YEAR / age;
            return (true, supplyRate, borrowRate);
        }
    }

    /// @notice Morpho's rates right now: the average since it last counted interest, which somebody does every minute or so.
    function spot(address asset) public view returns (uint256 supplyRate, uint256 borrowRate) {
        ILendingPool.ReserveData memory r = pool.getReserveData(asset);
        supplyRate = r.currentLiquidityRate / 1e9;
        borrowRate = r.currentVariableBorrowRate / 1e9;
    }

    /// @notice Whether nothing may open right now: someone could be moving the rate for the length of one call, or Morpho's borrow
    ///         index started again and has not reached its old height, so that a lock would pay nothing for a while. Closing,
    ///         settling and withdrawing never ask.
    /// @dev    Bits 57 and 60 of Aave's reserve settings: frozen and paused. `MorphoPool` sets the first. A millionth is far more than
    ///         rounding takes.
    function frozen(address asset) external view returns (bool) {
        if (pool.getReserveData(asset).configuration & (1 << 57 | 1 << 60) != 0) return true;
        (, uint256 borrowIndex) = current(asset);
        return pool.getReserveNormalizedVariableDebt(asset) < borrowIndex - borrowIndex / 1e6;
    }

    /// @notice Averages since midnight `anchorDays` ago. Slow to move, so a push that lasts hours barely shows here.
    function anchor(address asset) public view returns (uint256 supplyRate, uint256 borrowRate) {
        uint256 day = block.timestamp / 1 days - anchorDays;
        (Indexes memory o,) = _indexesAt(asset, day);
        uint256 age = block.timestamp - day * 1 days;
        (uint256 s, uint256 b) = current(asset);
        supplyRate = (s - o.supply) * RateMath.WAD / o.supply * RateMath.YEAR / age;
        borrowRate = (b - o.borrow) * RateMath.WAD / o.borrow * RateMath.YEAR / age;
    }

    /// @notice Low and high of four readings: the rate now, and its averages since the last reading that is an hour old (a 24th of
    ///         `window`), over `window`, and over the last `anchorDays`. The book takes the side that protects depositors.
    ///         The rate now can be moved for one call at no cost, the others only by really borrowing or lending for as long. Someone
    ///         who holds a thin market at an extreme for long enough can still move all four, which is why the book also limits
    ///         rates and total size.
    function band(address asset)
        external
        view
        returns (uint256 supplyLow, uint256 supplyHigh, uint256 borrowLow, uint256 borrowHigh)
    {
        (bool ready, uint256 s, uint256 b) = average(asset);
        if (!ready) revert NotReady();
        (supplyLow, supplyHigh, borrowLow, borrowHigh) = (s, s, b, b);
        for (uint256 i; i < (anchorDays == 0 ? 2 : 3); ++i) {
            if (i == 0) (s, b) = spot(asset);
            else if (i == 1) (, s, b) = _since(asset, window / SPACING_DIVISOR);
            else (s, b) = anchor(asset);
            (supplyLow, supplyHigh) = (Math.min(supplyLow, s), Math.max(supplyHigh, s));
            (borrowLow, borrowHigh) = (Math.min(borrowLow, b), Math.max(borrowHigh, b));
        }
    }

    function lastObservation(address asset) external view returns (Observation memory o) {
        uint256 n = count[asset];
        if (n != 0) o = _ring[asset][(n - 1) % SLOTS];
    }
}
