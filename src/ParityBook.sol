// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RateOracle} from "./RateOracle.sol";
import {ParityVault, IBook} from "./ParityVault.sol";
import {RateMath} from "./libraries/RateMath.sol";

/// @dev Positions are added up in seven sorts: fixed deposits, locks, and caps by strike. Kept apart so that a cap far from
///      paying never hides what is owed on another.
uint256 constant SORTS = 7;

interface IRenderer {
    function tokenURI(ParityBook book, uint256 id) external view returns (string memory);
}

/// @title  Parity: fixed rates on Morpho
/// @notice Three positions, one idea. LOCK: pay a fixed rate up front, receive Morpho's floating borrow rate.
///         CAP: pay a premium up front, receive the floating borrow rate above a strike. EARN: deposit, receive a
///         fixed rate. All of them are paid for in full when they open, and the vault sets aside the largest amount it
///         could owe on each. So there is no margin, no liquidation and no price feed, and every payout is covered.
/// @dev    Payouts do not follow Morpho's borrow index itself but a meter that copies it and never grows by more than one
///         day's part of `ceiling` in a day. It moves in steps from one recorded midnight to the next, so nobody's calls can
///         change it. Because of the limit no position can ever owe more than its own `maxPayout`, and positions can be
///         counted together without one hiding what another is owed.
contract ParityBook is ERC721, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    enum Kind {
        LOCK,
        EARN,
        CAP
    }

    struct Params {
        uint64 width; // how far the rate moves as the vault fills up
        uint64 feeRate; // yearly fee on the notional
        uint64 feeShare; // part of the fee that goes to the fee sink; the rest stays with depositors
        uint64 vol; // yearly standard deviation of the rate, prices caps
        uint64 ceiling; // Morpho's rate counts up to this much a year. Fixed at deploy
        uint64 maxUtil; // share of depositor money that may stand behind positions
        uint64 maxEarn; // no fixed deposit pays more than this, whatever Morpho's rate says
        uint64 minBorrow; // locks and caps are never priced as if the borrow rate were below this
        // Most that may be open at once, by kind, so filling one never blocks the others. Keep each well below the cash
        // that sits idle in Morpho's market, or holding the rate up until maturity could pay for itself.
        uint128 maxLock;
        uint128 maxDeposit;
        uint128 maxCap;
    }

    struct Position {
        Kind kind;
        uint40 start;
        uint40 maturity;
        uint64 rate; // fixed rate locked or earned; premium rate for a cap
        uint64 strike; // caps only
        uint128 notional;
        uint128 paid; // premium kept by the vault, or the deposit
        uint128 startIndex; // meter at the start
        uint128 maxPayout;
        uint128 fee; // earn only: fee for the sink, taken when the position ends
        // What the position was priced with. Closing early uses these too, so no later setting or price push can make an
        // open position worth more.
        uint64 mark; // borrow rate it was priced on
        uint64 vol;
        uint64 feeRate;
    }

    /// @dev Sums over positions of one sort. Fixed deposits use only the last three, with their interest and fee as `strikeRate`.
    struct Agg {
        uint256 premiumRate; // sum of paid / term, WAD per second
        uint256 premiumRateMat; // sum of the same times maturity
        uint256 units; // sum of notional / start index
        uint256 notional; // never zero while there are positions
        uint256 strikeRate; // sum of notional * strike / YEAR, WAD per second
        uint256 strikeRateStart;
    }

    struct Bucket {
        Agg[SORTS] sorts;
        uint256 whole; // sum of maxPayout + fee
        uint256 frozen; // still owed to positions that matured this day
        uint128 end; // meter at this midnight, once it has passed
        uint32 count;
    }

    /// @dev Borrow index with its growth limited to `ceiling`, at the last midnight that was rolled, and the index then.
    struct Meter {
        uint104 value;
        uint104 seen;
        uint40 at;
    }

    /// @dev The whole book in memory, so that views and `rollTo` walk through ended days with the same code.
    struct Totals {
        Agg[SORTS] sorts;
        uint256 frozen;
        uint256 ended;
        Meter meter;
        Meter careful;
    }

    struct Quote {
        uint256 rate; // what the taker gets or pays, a year
        uint256 cost; // taken from the taker now, fee included
        uint256 fee; // whole fee over the term
        uint256 maxPayout;
        uint256 maturity;
        uint256 utilization; // after the trade
    }

    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant UNIT = 1e36;
    uint256 public constant STRIKES = 5;

    IERC20 public immutable asset;
    RateOracle public immutable oracle;
    ParityVault public immutable vault;
    uint256 public immutable minNotional;
    /// @notice Most of Morpho's yearly rate that ever counts for a payout.
    uint256 public immutable ceiling;
    /// @notice Owns the settings. Meant to be a timelock.
    address public immutable governor;
    /// @notice Can stop new positions from opening. Can do nothing else; only the governor can allow them again.
    address public guardian;
    address public feeSink;
    IRenderer public renderer;
    Params public params;
    bool public paused;
    uint40 internal _pausedAt;

    uint256 public nextId = 1;
    uint256 public lastDay;
    uint256 public reserved;
    uint256 public frozenTotal;
    /// @notice The part of `reserved` that belongs to positions that have ended and wait for someone to settle them.
    uint256 public endedReserved;
    Meter public meter;
    Meter internal _careful;
    mapping(Kind => uint256) public openNotional;
    Agg[SORTS] internal _open;
    mapping(uint256 day => Bucket) internal _buckets;
    mapping(uint256 id => Position) internal _positions;

    event Opened(
        uint256 indexed id, address indexed owner, Kind indexed kind, uint256 notional, uint256 rate, uint256 strike, uint256 maturity, uint256 cost
    );
    event Closed(uint256 indexed id, address indexed owner, uint256 payout);
    event Settled(uint256 indexed id, address indexed owner, uint256 payout);
    event ParamsSet(Params params);
    event PausedSet(bool paused);
    event GuardianSet(address guardian);
    event FeeSinkSet(address feeSink);

    error Paused();
    error BadTerm();
    error BadStrike();
    error TooSmall();
    error RateMoved(uint256 rate);
    error CostTooHigh(uint256 cost);
    error VaultFull();
    error NoRate();
    error PoolFull();
    error NotHolder();
    error Matured();
    error NotMatured();
    error OnlyGovernor();
    error OutOfBounds();
    error PayoutTooLow(uint256 maxPayout);
    error MarketFull();

    constructor(
        IERC20Metadata asset_,
        IERC20 receipt_,
        RateOracle oracle_,
        uint256 depositCap,
        address governor_,
        address guardian_,
        address feeSink_,
        IRenderer renderer_,
        Params memory params_
    ) ERC721(string.concat("Parity ", asset_.symbol(), " Positions"), string.concat("PARITY-", asset_.symbol())) {
        asset = asset_;
        oracle = oracle_;
        vault = new ParityVault(asset_, receipt_, oracle_.pool(), IBook(address(this)), depositCap, Math.min(uint256(params_.maxUtil) * 5 / 4, WAD), oracle_.anchorDays() * 12 hours);
        governor = governor_;
        guardian = guardian_;
        feeSink = feeSink_;
        renderer = renderer_;
        minNotional = 10 * 10 ** asset_.decimals();
        lastDay = block.timestamp / 1 days;
        ceiling = params_.ceiling;
        (, uint256 index) = oracle_.current(address(asset_));
        meter = Meter(1e27, uint104(index), uint40(block.timestamp));
        _careful = meter;
        _setParams(params_);
    }

    // ------------------------------------------------------------------ quotes

    function isTerm(uint256 term) public pure returns (bool) {
        return term == 7 days || term == 30 days || term == 90 days || term == 180 days;
    }

    /// @notice Caps come in five strikes: 4%, 6%, 8%, 10% and 15%.
    function strikeAt(uint256 i) public pure returns (uint256) {
        return i < STRIKES - 1 ? 0.04e18 + i * 0.02e18 : 0.15e18;
    }

    function isStrike(uint256 strike) public pure returns (bool) {
        for (uint256 i; i < STRIKES; ++i) {
            if (strike == strikeAt(i)) return true;
        }
        return false;
    }

    /// @notice Positions end at the first 00:00 UTC that is at least `term` away.
    function maturityOf(uint256 term) public view returns (uint256) {
        return (block.timestamp + term + 1 days - 1) / 1 days * 1 days;
    }

    /// @notice Price a position. `strike` is only used by caps.
    function quote(Kind kind, uint256 term, uint256 notional, uint256 strike) public view returns (Quote memory q) {
        if (!isTerm(term)) revert BadTerm();
        if (kind == Kind.CAP ? !isStrike(strike) : strike != 0) revert BadStrike();
        Params memory p = params;
        q.maturity = maturityOf(term);
        uint256 t = q.maturity - block.timestamp;
        (uint256 supplyLow,,, uint256 borrowHigh) = oracle.band(address(asset));
        q.fee = notional.mulDiv(uint256(p.feeRate) * t, WAD * YEAR, Math.Rounding.Ceil);

        if (kind == Kind.EARN) {
            if (supplyLow > p.maxEarn) supplyLow = p.maxEarn;
            uint256 spread;
            (q.utilization, spread) = _spread(p.width, notional.mulDiv(supplyLow * t, WAD * YEAR) + q.fee);
            spread += p.feeRate;
            if (supplyLow <= spread) revert NoRate();
            q.rate = supplyLow - spread;
            q.cost = notional;
            q.maxPayout = notional + notional.mulDiv(q.rate * t, WAD * YEAR);
        } else {
            if (borrowHigh < p.minBorrow) borrowHigh = p.minBorrow;
            uint256 x = _mostGrowth(q.maturity);
            q.maxPayout = notional.mulDiv(x - strike * t / YEAR, WAD);
            uint256 top = x * YEAR / t;
            // Morpho's debt compounds, so a flat rate charges more than rate times time. The price has to include that.
            x = borrowHigh * t / YEAR;
            borrowHigh = borrowHigh.mulDiv(WAD + x / 2 + x * x / (6 * WAD), WAD, Math.Rounding.Ceil);
            uint256 fair = _expected(borrowHigh, int256(strike), int256(top), RateMath.scale(p.vol, t));
            uint256 paid = notional.mulDiv(fair * t, WAD * YEAR);
            uint256 spread;
            (q.utilization, spread) = _spread(p.width, q.maxPayout.saturatingSub(paid));
            q.rate = fair + spread + p.feeRate;
            q.cost = notional.mulDiv(q.rate * t, WAD * YEAR, Math.Rounding.Ceil);
            // Never sell what cannot pay back what it costs. Today's allowance may not have been used yet, and the meter can catch
            // up at once: with that on top of the whole price, no more than `maxPayout` is ever counted as owed.
            if (q.cost + notional.mulDiv(ceiling * (block.timestamp % 1 days), WAD * YEAR, Math.Rounding.Ceil) > q.maxPayout) revert NoRate();
        }
    }

    /// @dev The most the meter can still grow by until `maturity`, compounding included: e^x - 1 is never above
    ///      x / (1 - x / 2). Counted from the last midnight, because today's allowance may not have been used yet.
    function _mostGrowth(uint256 maturity) internal view returns (uint256 x) {
        x = ceiling * (maturity - block.timestamp / 1 days * 1 days) / YEAR;
        x = x.mulDiv(2 * WAD, 2 * WAD - x, Math.Rounding.Ceil);
    }

    function _expected(uint256 f, int256 k, int256 c, uint256 s) internal pure returns (uint256) {
        return RateMath.callRate(int256(f), k, s) - Math.min(RateMath.callRate(int256(f), c, s), RateMath.callRate(int256(f), k, s));
    }

    /// @dev Priced at the middle of the move, so splitting a trade into slices saves nothing. Price and limit look only at
    ///      money that has been here for days and is not waiting to leave.
    function _spread(uint256 width, uint256 extra) internal view returns (uint256 utilization, uint256 spread) {
        uint256 money = vault.backing();
        if (money == 0) return (type(uint128).max, 0);
        uint256 risk = atRisk();
        utilization = (risk + extra).mulDiv(WAD, money, Math.Rounding.Ceil);
        spread = width.mulDiv(2 * risk + extra, 2 * money, Math.Rounding.Ceil);
    }

    /// @notice Most that open positions can still cost depositors, on top of what is already counted as owed. A position
    ///         that has ended has a fixed result, so it no longer counts, settled or not.
    function atRisk() public view returns (uint256) {
        Totals memory t = _totals();
        return (reserved - t.ended).saturatingSub(_owedNow(t));
    }

    // ------------------------------------------------------------------ open

    /// @notice Open a position for `to`. The caller pays.
    /// @param limitRate LOCK and CAP: highest rate to accept. EARN: lowest.
    /// @param maxCost   Most to take from the caller.
    /// @param minPayout Least the position must be able to pay: the exact return for EARN, the ceiling for the others.
    function open(
        Kind kind,
        uint256 term,
        uint256 notional,
        uint256 strike,
        uint256 limitRate,
        uint256 maxCost,
        uint256 minPayout,
        address to
    ) external nonReentrant returns (uint256 id, Quote memory q) {
        if (paused) revert Paused();
        if (notional < minNotional) revert TooSmall();
        roll();
        q = quote(kind, term, notional, strike);
        if (q.utilization > params.maxUtil) revert VaultFull();
        if (kind == Kind.EARN ? q.rate < limitRate : q.rate > limitRate) revert RateMoved(q.rate);
        if (q.cost > maxCost) revert CostTooHigh(q.cost);
        if (q.maxPayout < minPayout) revert PayoutTooLow(q.maxPayout);
        // Fixed deposits also stay below twice what backs them, or one of them could keep most of depositors' money from leaving.
        uint256 most = kind == Kind.LOCK ? params.maxLock : kind == Kind.EARN ? Math.min(params.maxDeposit, 2 * vault.backing()) : params.maxCap;
        if (openNotional[kind] + notional > most) revert MarketFull();
        if (oracle.frozen(address(asset))) revert PoolFull();

        uint256 sinkFee = q.fee.mulDiv(params.feeShare, WAD);
        Position memory p = Position({
            kind: kind,
            start: uint40(block.timestamp),
            maturity: uint40(q.maturity),
            rate: uint64(q.rate),
            strike: uint64(strike),
            notional: uint128(notional),
            paid: uint128(kind == Kind.EARN ? notional : q.cost - sinkFee),
            startIndex: uint128(meterNow()),
            maxPayout: uint128(q.maxPayout),
            fee: uint128(kind == Kind.EARN ? sinkFee : 0),
            mark: uint64(_mark()),
            vol: params.vol,
            feeRate: params.feeRate
        });
        id = nextId++;
        _positions[id] = p;
        _book(p, true);

        asset.safeTransferFrom(msg.sender, address(vault), q.cost);
        if (kind != Kind.EARN) vault.pay(feeSink, sinkFee);
        vault.invest();
        // A fixed deposit is paid for by what Morpho pays the vault. If Morpho is not taking deposits, do not sell one.
        if (kind == Kind.EARN && asset.balanceOf(address(vault)) != 0) revert PoolFull();
        if (!vault.covers()) revert VaultFull();
        _mint(to, id);
        emit Opened(id, to, kind, notional, q.rate, strike, q.maturity, q.cost);
    }

    // ------------------------------------------------------------------ close and settle

    function _mark() internal view returns (uint256) {
        (,,, uint256 borrowHigh) = oracle.band(address(asset));
        return Math.max(borrowHigh, params.minBorrow);
    }

    /// @notice What the vault pays to take a position back before maturity: what has built up so far, plus a value for
    ///         the time left that is never better than on the day it opened. Gains from rates moving since then are paid
    ///         at maturity, from what Morpho really charged, and never from a price that someone could have pushed.
    function closeValue(uint256 id) public view returns (uint256 value) {
        Position memory p = _positions[id];
        _requireOwned(id);
        if (block.timestamp >= p.maturity) revert Matured();
        uint256 left = p.maturity - block.timestamp;
        uint256 done = block.timestamp - p.start;
        uint256 most = p.maxPayout;
        (, uint256 supplyHigh, uint256 borrowLow,) = oracle.band(address(asset));
        if (p.kind == Kind.EARN) {
            // Deposit, interest so far, and the gain or loss of handing the rest of the term back at today's rate.
            value = p.notional + uint256(p.notional).mulDiv(p.rate * done, WAD * YEAR);
            uint256 now_ = supplyHigh + p.feeRate;
            if (now_ > p.rate) value = value.saturatingSub(uint256(p.notional).mulDiv((now_ - p.rate) * left, WAD * YEAR, Math.Rounding.Ceil));
        } else {
            // Expected payout at maturity given what has already accrued.
            uint256 accrued = _floating(p, meterNow());
            uint256 total = done + left;
            // Never pay for growth that the ceiling leaves no room for any more.
            most = Math.min(
                most,
                (accrued + (p.notional + accrued).mulDiv(_mostGrowth(p.maturity), WAD)).saturatingSub(
                    uint256(p.notional).mulDiv(uint256(p.strike) * total, WAD * YEAR)
                )
            );
            int256 soFar = int256(accrued.mulDiv(WAD * YEAR, uint256(p.notional) * left));
            int256 k = int256(uint256(p.strike) * total / left) - soFar;
            int256 c = k + int256(most.mulDiv(WAD * YEAR, uint256(p.notional) * left));
            uint256 rate = _expected(Math.min(borrowLow, p.mark), k, c, RateMath.scale(p.vol, left));
            value = uint256(p.notional).mulDiv(rate * left, WAD * YEAR);
            value = value.saturatingSub(uint256(p.notional).mulDiv(uint256(p.feeRate) * left, WAD * YEAR, Math.Rounding.Ceil));
        }
        if (value > most) value = most;
    }

    /// @notice Leave early at the vault's price. Always open, also when new positions are paused.
    function close(uint256 id, uint256 minOut) external nonReentrant returns (uint256 payout) {
        address owner = _requireOwned(id);
        _checkAuthorized(owner, msg.sender, id);
        roll();
        payout = closeValue(id);
        if (payout < minOut) revert CostTooHigh(payout);
        Position memory p = _positions[id];
        uint256 carried = liabilities();
        _book(p, false);
        delete _positions[id];
        _burn(id);
        vault.pay(owner, payout);
        uint256 fee = uint256(p.fee).mulDiv(block.timestamp - p.start, p.maturity - p.start);
        vault.pay(feeSink, fee);
        // When less is owed than was counted, depositors get the difference over a few days, so nobody can time a deposit
        // to catch it.
        uint256 owed = liabilities() + payout + fee;
        if (carried > owed) vault.shareGain(carried - owed);
        emit Closed(id, owner, payout);
    }

    /// @notice What a matured position pays.
    function settleValue(uint256 id) public view returns (uint256) {
        Position memory p = _positions[id];
        _requireOwned(id);
        if (block.timestamp < p.maturity) revert NotMatured();
        if (p.kind == Kind.EARN) return p.maxPayout;
        uint256 day = p.maturity / 1 days;
        uint256 end = _buckets[day].end;
        if (day > lastDay) {
            (, Meter memory careful) = _meterTo(day);
            end = careful.value;
        }
        return _payoff(p, end);
    }

    /// @notice Pay out a matured position to its holder. Anyone may call.
    function settle(uint256 id) public nonReentrant returns (uint256 payout) {
        address owner = _requireOwned(id);
        roll();
        payout = settleValue(id);
        Position memory p = _positions[id];
        Bucket storage b = _buckets[p.maturity / 1 days];
        uint256 owed = payout + p.fee;
        --b.count;
        uint256 release = b.count == 0 ? b.frozen : Math.min(owed, b.frozen);
        b.frozen -= release;
        frozenTotal -= release;
        reserved -= uint256(p.maxPayout) + p.fee;
        endedReserved -= uint256(p.maxPayout) + p.fee;
        openNotional[p.kind] -= p.notional;
        delete _positions[id];
        _burn(id);
        vault.pay(owner, payout);
        vault.pay(feeSink, p.fee);
        emit Settled(id, owner, payout);
    }

    function _payoff(Position memory p, uint256 endIndex) internal pure returns (uint256 v) {
        uint256 floating = _floating(p, endIndex);
        uint256 hurdle = uint256(p.notional).mulDiv(uint256(p.strike) * (p.maturity - p.start), WAD * YEAR, Math.Rounding.Ceil);
        v = Math.min(floating.saturatingSub(hurdle), p.maxPayout);
    }

    /// @dev A midnight fixed cautiously can lie just below a reading taken shortly before it.
    function _floating(Position memory p, uint256 value) internal pure returns (uint256) {
        return uint256(p.notional).mulDiv(value.saturatingSub(p.startIndex), p.startIndex);
    }

    // ------------------------------------------------------------------ accounting

    /// @dev The meter for a reading of the borrow index at a time less than a day after `m`.
    function _meterAt(Meter memory m, uint256 index, uint256 at) internal view returns (uint256) {
        uint256 growth = index.saturatingSub(m.seen);
        uint256 most = uint256(m.seen).mulDiv(ceiling * (at - m.at), WAD * YEAR);
        return m.value + uint256(m.value).mulDiv(Math.min(growth, most), m.seen);
    }

    /// @dev One step, from a midnight to the next, for both meters. Positions that end there settle on `careful`. The two only
    ///      differ while the oracle has to fix midnights cautiously, and are one again at the next that was recorded in time.
    ///      The careful one never counts what the ceiling already took from the other.
    function _next(Meter memory m, Meter memory careful, uint256 day) internal view returns (Meter memory, Meter memory) {
        (uint256 fixed_, uint256 line) = oracle.borrowIndexAt(address(asset), day);
        m = _step(m, line, day * 1 days);
        if (fixed_ == line) return (m, m);
        careful = _step(careful, fixed_, day * 1 days);
        if (careful.value > m.value) careful.value = m.value;
        return (m, careful);
    }

    function _step(Meter memory m, uint256 index, uint256 at) internal view returns (Meter memory) {
        return Meter(uint104(_meterAt(m, index, at)), uint104(Math.max(m.seen, index)), uint40(at));
    }

    function _meterTo(uint256 to) internal view returns (Meter memory m, Meter memory careful) {
        (m, careful) = (meter, _careful);
        for (uint256 day = lastDay; day < to;) {
            (m, careful) = _next(m, careful, ++day);
        }
    }

    /// @notice The meter right now.
    function meterNow() public view returns (uint256) {
        (, uint256 index) = oracle.current(address(asset));
        (Meter memory m,) = _meterTo(block.timestamp / 1 days);
        return _meterAt(m, index, block.timestamp);
    }

    function _load(Agg[SORTS] storage from) internal view returns (Agg[SORTS] memory s) {
        for (uint256 i; i < SORTS; ++i) {
            if (from[i].notional != 0) s[i] = from[i];
        }
    }

    /// @dev Move `t` past the midnight of `day`: fix what that day's positions are owed and take them out of the rest.
    function _endDay(Totals memory t, uint256 day) internal view returns (uint256 owed) {
        (t.meter, t.careful) = _next(t.meter, t.careful, day);
        Bucket storage b = _buckets[day];
        if (b.count == 0) return 0;
        Agg[SORTS] memory s = _load(b.sorts);
        owed = _owed(s, t.careful.value, day * 1 days);
        t.frozen += owed;
        t.ended += b.whole;
        for (uint256 i; i < SORTS; ++i) {
            t.sorts[i] = _mix(t.sorts[i], s[i], false);
        }
    }

    function _stored() internal view returns (Totals memory) {
        return Totals(_load(_open), frozenTotal, endedReserved, meter, _careful);
    }

    /// @dev The book as it stands now, also when nobody has rolled it past the last midnights yet.
    function _totals() internal view returns (Totals memory t) {
        t = _stored();
        uint256 today = block.timestamp / 1 days;
        for (uint256 day = lastDay; day < today;) {
            _endDay(t, ++day);
        }
    }

    /// @notice Fix the result of every day that has ended. Runs before anything that moves money; anyone may call.
    function roll() public {
        rollTo(type(uint256).max);
    }

    /// @notice The same, but only up to and including `day`. After months without a call, all of it may need more gas than one
    ///         transaction may use; then do it in parts. The result is the same.
    function rollTo(uint256 to) public {
        oracle.poke(address(asset));
        to = Math.min(to, block.timestamp / 1 days);
        uint256 day = lastDay;
        if (to <= day) return;
        Totals memory t = _stored();
        while (day < to) {
            uint256 owed = _endDay(t, ++day);
            Bucket storage b = _buckets[day];
            if (b.count != 0) (b.frozen, b.end) = (owed, t.careful.value);
        }
        (lastDay, frozenTotal, endedReserved, meter, _careful) = (to, t.frozen, t.ended, t.meter, t.careful);
        for (uint256 i; i < SORTS; ++i) {
            if (_open[i].notional != t.sorts[i].notional) _open[i] = t.sorts[i];
        }
    }

    /// @notice Everything accrued to position holders so far: deposits with interest, unearned premiums, and floating
    ///         interest already due.
    function liabilities() public view returns (uint256) {
        Totals memory t = _totals();
        return t.frozen + _owedNow(t);
    }

    function _owedNow(Totals memory t) internal view returns (uint256) {
        (, uint256 index) = oracle.current(address(asset));
        return _owed(t.sorts, _meterAt(t.meter, index, block.timestamp), block.timestamp);
    }

    function _owed(Agg[SORTS] memory s, uint256 value, uint256 at) internal pure returns (uint256 sum) {
        for (uint256 i; i < SORTS; ++i) {
            Agg memory a = s[i];
            uint256 fixed_ = (a.strikeRate * at).saturatingSub(a.strikeRateStart) / WAD;
            if (i == 0) {
                sum = a.notional + fixed_;
            } else if (a.notional != 0) {
                sum += a.premiumRateMat.saturatingSub(a.premiumRate * at) / WAD; // premiums not earned yet
                sum += a.units.mulDiv(value, UNIT).saturatingSub(a.notional).saturatingSub(fixed_);
            }
        }
    }

    function _book(Position memory p, bool add) internal {
        Bucket storage b = _buckets[p.maturity / 1 days];
        uint256 whole = uint256(p.maxPayout) + p.fee;
        uint256 t = p.maturity - p.start;
        uint256 i;
        Agg memory a;
        a.notional = p.notional;
        if (p.kind == Kind.EARN) {
            a.strikeRate = uint256(p.notional) * p.rate / YEAR + uint256(p.fee) * WAD / t;
        } else {
            a.premiumRate = uint256(p.paid) * WAD / t;
            a.premiumRateMat = a.premiumRate * p.maturity;
            a.units = uint256(p.notional).mulDiv(UNIT, p.startIndex);
            a.strikeRate = uint256(p.notional) * p.strike / YEAR;
            i = 1;
            if (p.kind == Kind.CAP) while (strikeAt(i++ - 1) != p.strike) {}
        }
        a.strikeRateStart = a.strikeRate * p.start;
        _open[i] = _mix(_open[i], a, add);
        b.sorts[i] = _mix(b.sorts[i], a, add);
        if (add) {
            reserved += whole;
            b.whole += whole;
            openNotional[p.kind] += p.notional;
            ++b.count;
        } else {
            reserved -= whole;
            b.whole -= whole;
            openNotional[p.kind] -= p.notional;
            --b.count;
        }
    }

    function _mix(Agg memory g, Agg memory a, bool add) internal pure returns (Agg memory) {
        return Agg(
            _sum(g.premiumRate, a.premiumRate, add),
            _sum(g.premiumRateMat, a.premiumRateMat, add),
            _sum(g.units, a.units, add),
            _sum(g.notional, a.notional, add),
            _sum(g.strikeRate, a.strikeRate, add),
            _sum(g.strikeRateStart, a.strikeRateStart, add)
        );
    }

    function _sum(uint256 a, uint256 b, bool add) internal pure returns (uint256) {
        return add ? a + b : a - b;
    }

    // ------------------------------------------------------------------ views

    function position(uint256 id) external view returns (Position memory) {
        _requireOwned(id);
        return _positions[id];
    }

    function tokenURI(uint256 id) public view override returns (string memory) {
        _requireOwned(id);
        return renderer.tokenURI(this, id);
    }

    // ------------------------------------------------------------------ settings

    modifier onlyGovernor() {
        if (msg.sender != governor) revert OnlyGovernor();
        _;
    }

    /// @notice Change prices for new positions. Open positions keep the rate they were opened with.
    function setParams(Params calldata p) external onlyGovernor {
        _setParams(p);
    }

    function setGuardian(address g) external onlyGovernor {
        guardian = g;
        emit GuardianSet(g);
    }

    function setFeeSink(address f) external onlyGovernor {
        if (f == address(0)) revert OutOfBounds();
        feeSink = f;
        emit FeeSinkSet(f);
    }

    /// @notice A pause stands for at least 48 hours, also when lifting it was announced before it began.
    function setPaused(bool p) external {
        if (msg.sender != governor && !(p && msg.sender == guardian)) revert OnlyGovernor();
        if (!p && block.timestamp < _pausedAt + 48 hours) revert Paused();
        if (p && !paused) _pausedAt = uint40(block.timestamp);
        paused = p;
        emit PausedSet(p);
    }

    function _setParams(Params memory p) internal {
        if (
            p.width < 0.02e18 || p.width > 0.2e18 || p.feeRate > 0.01e18 || p.feeShare > WAD || p.vol < 0.04e18 || p.vol > 0.3e18
                || p.ceiling != ceiling || ceiling < 0.2e18 || ceiling > 0.5e18 || uint256(p.maxUtil) * 5 / 4 > vault.exitUtil() || p.maxEarn > 0.15e18
                || p.minBorrow > 0.1e18 || Math.max(p.maxLock, Math.max(p.maxDeposit, p.maxCap)) / 4 > vault.depositCap()
        ) revert OutOfBounds();
        params = p;
        emit ParamsSet(p);
    }
}
