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

interface IRenderer {
    function tokenURI(ParityBook book, uint256 id) external view returns (string memory);
}

/// @title  Parity: fixed rates on Tydro
/// @notice Three positions, one idea. LOCK: pay a fixed rate up front, receive Tydro's floating borrow rate.
///         CAP: pay a premium up front, receive the floating borrow rate above a strike. EARN: deposit, receive a
///         fixed rate. All of them are paid for in full when they open, and the vault sets aside the largest amount it
///         could owe on each. So there is no margin, no liquidation and no price feed, and every payout is covered.
/// @dev    Payouts do not follow Tydro's borrow index itself but a meter that copies it and never grows faster than
///         `ceiling` a year. Because of that no position can ever owe more than its own `maxPayout`, and positions can be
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
        uint64 ceiling; // Tydro's rate counts up to this much a year. Fixed at deploy
        uint64 maxUtil; // share of depositor money that may stand behind positions
        uint64 maxEarn; // no fixed deposit pays more than this, whatever Tydro's rate says
        uint64 minBorrow; // locks and caps are never priced as if the borrow rate were below this
        // Most that may be open at once, by kind, so filling one never blocks the others. Keep each well below the cash
        // that sits idle in Tydro's market, or holding the rate up until maturity could pay for itself.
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

    struct Agg {
        uint256 premiumRate; // sum of paid / term, WAD per second
        uint256 premiumRateMat; // sum of the same times maturity
        uint256 units; // sum of notional / start index
        uint256 notional;
        uint256 strikeRate; // sum of notional * strike / YEAR, WAD per second
        uint256 strikeRateStart;
    }

    struct EarnAgg {
        uint256 principal;
        uint256 rate; // sum of principal * rate / YEAR, WAD per second
        uint256 rateStart;
    }

    struct Bucket {
        Agg lock;
        mapping(uint256 strike => Agg) cap;
        EarnAgg earn;
        uint256 frozen; // still owed to positions that matured this day
        uint128 end; // meter at this midnight, once it has passed
        uint32 count;
    }

    /// @dev Borrow index with its growth limited to `ceiling`, and the reading it was last moved with.
    struct Meter {
        uint104 value;
        uint104 seen;
        uint40 at;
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
    uint256 internal constant ROUNDING = 2;
    uint256 public constant STRIKES = 5;

    IERC20 public immutable asset;
    RateOracle public immutable oracle;
    ParityVault public immutable vault;
    uint256 public immutable minNotional;
    /// @notice Most of Tydro's yearly rate that ever counts for a payout.
    uint256 public immutable ceiling;
    /// @notice Owns the settings. Meant to be a timelock.
    address public immutable governor;
    /// @notice Can stop new positions from opening. Can do nothing else; only the governor can allow them again.
    address public guardian;
    address public feeSink;
    IRenderer public renderer;
    Params public params;
    bool public paused;

    uint256 public nextId = 1;
    uint256 public lastDay;
    uint256 public reserved;
    uint256 public frozenTotal;
    Meter public meter;
    Agg public locks;
    /// @notice Caps are kept apart by strike, so one far from paying never hides what is owed on another.
    mapping(uint256 strike => Agg) public caps;
    mapping(Kind => uint256) public openNotional;
    EarnAgg public earns;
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
    error TydroFull();
    error NotHolder();
    error Matured();
    error NotMatured();
    error OnlyGovernor();
    error OutOfBounds();
    error PayoutTooLow(uint256 maxPayout);
    error MarketFull();

    constructor(
        IERC20Metadata asset_,
        IERC20 aToken_,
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
        vault = new ParityVault(asset_, aToken_, oracle_.pool(), IBook(address(this)), depositCap, Math.min(uint256(params_.maxUtil) * 5 / 4, WAD), oracle_.anchorDays() * 12 hours);
        governor = governor_;
        guardian = guardian_;
        feeSink = feeSink_;
        renderer = renderer_;
        minNotional = 10 * 10 ** asset_.decimals();
        lastDay = block.timestamp / 1 days;
        ceiling = params_.ceiling;
        (, uint256 index) = oracle_.current(address(asset_));
        meter = Meter(1e27, uint104(index), uint40(block.timestamp));
        _setParams(params_);
    }

    // ------------------------------------------------------------------ quotes

    function isTerm(uint256 term) public pure returns (bool) {
        return term == 7 days || term == 30 days || term == 90 days || term == 180 days;
    }

    /// @notice Caps come in five strikes: 4%, 6%, 8%, 10% and 15%.
    function strikeAt(uint256 i) public pure returns (uint256) {
        return [uint256(0.04e18), 0.06e18, 0.08e18, 0.1e18, 0.15e18][i];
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
            // The most the meter can grow by, compounding included: e^x - 1 is never above x / (1 - x / 2).
            uint256 x = ceiling * t / YEAR;
            x = x.mulDiv(2 * WAD, 2 * WAD - x, Math.Rounding.Ceil);
            q.maxPayout = notional.mulDiv(x - strike * t / YEAR, WAD);
            uint256 top = x * YEAR / t;
            // Tydro's debt compounds, so a flat rate charges more than rate times time. The price has to include that.
            x = borrowHigh * t / YEAR;
            borrowHigh = borrowHigh.mulDiv(WAD + x / 2 + x * x / (6 * WAD), WAD, Math.Rounding.Ceil);
            uint256 fair = _expected(borrowHigh, int256(strike), int256(top), RateMath.scale(p.vol, t));
            uint256 paid = notional.mulDiv(fair * t, WAD * YEAR);
            uint256 spread;
            (q.utilization, spread) = _spread(p.width, q.maxPayout.saturatingSub(paid));
            q.rate = fair + spread + p.feeRate;
            q.cost = notional.mulDiv(q.rate * t, WAD * YEAR, Math.Rounding.Ceil);
            // Never sell what cannot pay back what it costs.
            if (q.cost > q.maxPayout) revert NoRate();
        }
    }

    function _expected(uint256 f, int256 k, int256 c, uint256 s) internal pure returns (uint256) {
        return RateMath.callRate(int256(f), k, s) - Math.min(RateMath.callRate(int256(f), c, s), RateMath.callRate(int256(f), k, s));
    }

    /// @dev Priced at the middle of the move, so splitting a trade into slices saves nothing. The price looks at money that
    ///      has been here for days, so it cannot be lowered with a deposit that leaves again, nor raised by asking to leave
    ///      and changing one's mind. The limit also leaves out money that is waiting to leave.
    function _spread(uint256 width, uint256 extra) internal view returns (uint256 utilization, uint256 spread) {
        (uint256 settled, uint256 staying) = vault.backing();
        if (staying == 0) return (type(uint128).max, 0);
        uint256 risk = atRisk();
        utilization = (risk + extra).mulDiv(WAD, staying, Math.Rounding.Ceil);
        spread = width.mulDiv(2 * risk + extra, 2 * settled, Math.Rounding.Ceil);
    }

    /// @notice Most that open positions can still cost depositors, on top of what is already counted as owed.
    function atRisk() public view returns (uint256) {
        return reserved.saturatingSub(_liabilities());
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
        if (openNotional[kind] + notional > (kind == Kind.LOCK ? params.maxLock : kind == Kind.EARN ? params.maxDeposit : params.maxCap)) {
            revert MarketFull();
        }
        // Bits 57 and 60 of Aave's reserve settings: frozen and paused.
        if (oracle.pool().getReserveData(address(asset)).configuration & (1 << 57 | 1 << 60) != 0) revert TydroFull();

        uint256 sinkFee = q.fee.mulDiv(params.feeShare, WAD);
        Position memory p = Position({
            kind: kind,
            start: uint40(block.timestamp),
            maturity: uint40(q.maturity),
            rate: uint64(q.rate),
            strike: uint64(strike),
            notional: uint128(notional),
            paid: uint128(kind == Kind.EARN ? notional : q.cost - sinkFee),
            startIndex: meter.value, // `roll` has just brought it up to now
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
        // A fixed deposit is paid for by what Tydro pays the vault. If Tydro is not taking deposits, do not sell one.
        if (kind == Kind.EARN && asset.balanceOf(address(vault)) != 0) revert TydroFull();
        if (vault.grossAssets() + ROUNDING < reserved) revert VaultFull();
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
    ///         at maturity, from what Tydro really charged, and never from a price that someone could have pushed.
    function closeValue(uint256 id) public view returns (uint256 value) {
        Position memory p = _positions[id];
        _requireOwned(id);
        if (block.timestamp >= p.maturity) revert Matured();
        uint256 left = p.maturity - block.timestamp;
        uint256 done = block.timestamp - p.start;
        (, uint256 supplyHigh, uint256 borrowLow,) = oracle.band(address(asset));
        if (p.kind == Kind.EARN) {
            // Deposit, interest so far, and the gain or loss of handing the rest of the term back at today's rate.
            value = p.notional + uint256(p.notional).mulDiv(p.rate * done, WAD * YEAR);
            uint256 now_ = supplyHigh + p.feeRate;
            if (now_ > p.rate) value = value.saturatingSub(uint256(p.notional).mulDiv((now_ - p.rate) * left, WAD * YEAR, Math.Rounding.Ceil));
        } else {
            // Expected payout at maturity given what has already accrued.
            uint256 accrued = uint256(p.notional).mulDiv(_meterNow() - p.startIndex, p.startIndex);
            uint256 total = done + left;
            int256 soFar = int256(accrued.mulDiv(WAD * YEAR, uint256(p.notional) * left));
            int256 k = int256(uint256(p.strike) * total / left) - soFar;
            int256 c = k + int256(uint256(p.maxPayout).mulDiv(WAD * YEAR, uint256(p.notional) * left));
            uint256 rate = _expected(Math.min(borrowLow, p.mark), k, c, RateMath.scale(p.vol, left));
            value = uint256(p.notional).mulDiv(rate * left, WAD * YEAR);
            value = value.saturatingSub(uint256(p.notional).mulDiv(uint256(p.feeRate) * left, WAD * YEAR, Math.Rounding.Ceil));
        }
        if (value > p.maxPayout) value = p.maxPayout;
    }

    /// @notice Leave early at the vault's price. Always open, also when new positions are paused.
    function close(uint256 id, uint256 minOut) external nonReentrant returns (uint256 payout) {
        address owner = _requireOwned(id);
        _checkAuthorized(owner, msg.sender, id);
        roll();
        payout = closeValue(id);
        if (payout < minOut) revert CostTooHigh(payout);
        Position memory p = _positions[id];
        uint256 carried = _liabilities();
        _book(p, false);
        delete _positions[id];
        _burn(id);
        vault.pay(owner, payout);
        uint256 fee = uint256(p.fee).mulDiv(block.timestamp - p.start, p.maturity - p.start);
        vault.pay(feeSink, fee);
        // When less is owed than was counted, depositors get the difference over a few days, so nobody can time a deposit
        // to catch it.
        uint256 owed = _liabilities() + payout + fee;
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
        return _payoff(p, day <= lastDay ? _buckets[day].end : _meterAtMidnight(day));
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
        openNotional[p.kind] -= p.notional;
        delete _positions[id];
        _burn(id);
        vault.pay(owner, payout);
        vault.pay(feeSink, p.fee);
        emit Settled(id, owner, payout);
    }

    function _payoff(Position memory p, uint256 endIndex) internal pure returns (uint256 v) {
        uint256 floating = uint256(p.notional).mulDiv(endIndex - p.startIndex, p.startIndex);
        uint256 hurdle = uint256(p.notional).mulDiv(uint256(p.strike) * (p.maturity - p.start), WAD * YEAR, Math.Rounding.Ceil);
        v = Math.min(floating.saturatingSub(hurdle), p.maxPayout);
    }

    // ------------------------------------------------------------------ accounting

    /// @dev The meter for a reading of the borrow index at a time since it was last moved. Always worked out from that last
    ///      move, so a midnight fixed cautiously takes nothing from positions that go on past it.
    function _meterAt(uint256 index, uint256 at) internal view returns (uint256) {
        Meter memory m = meter;
        // A midnight fixed late uses a cautious index, which may sit below the last one seen.
        uint256 growth = index.saturatingSub(m.seen);
        uint256 most = uint256(m.seen).mulDiv(ceiling * (at - m.at), WAD * YEAR);
        return m.value + uint256(m.value).mulDiv(Math.min(growth, most), m.seen);
    }

    function _meterNow() internal view returns (uint256) {
        (, uint256 index) = oracle.current(address(asset));
        return _meterAt(index, block.timestamp);
    }

    function _meterAtMidnight(uint256 day) internal view returns (uint256) {
        return _meterAt(oracle.borrowIndexAt(address(asset), day), day * 1 days);
    }

    /// @notice Fix the result of every day that has ended. Runs before anything that moves money; anyone may call.
    function roll() public {
        oracle.poke(address(asset));
        uint256 today = block.timestamp / 1 days;
        uint256 day = lastDay;
        while (day < today) {
            Bucket storage b = _buckets[++day];
            if (b.count == 0) continue;
            uint256 value = _meterAtMidnight(day);
            uint256 at = day * 1 days;
            uint256 owed = _earnOwed(b.earn, at) + _payerOwed(b.lock, value, at);
            _subEarn(earns, b.earn);
            _sub(locks, b.lock);
            for (uint256 i; i < STRIKES; ++i) {
                Agg memory c = b.cap[strikeAt(i)];
                if (c.notional == 0) continue;
                owed += _payerOwed(c, value, at);
                _sub(caps[strikeAt(i)], c);
            }
            b.end = uint128(value);
            b.frozen = owed;
            frozenTotal += owed;
        }
        lastDay = today;
        if (meter.at != block.timestamp) {
            (, uint256 index) = oracle.current(address(asset));
            meter = Meter(uint104(_meterAt(index, block.timestamp)), uint104(index), uint40(block.timestamp));
        }
    }

    /// @notice Everything accrued to position holders so far: deposits with interest, unearned premiums, and floating
    ///         interest already due.
    function liabilities() external view returns (uint256) {
        return _liabilities();
    }

    function _liabilities() internal view returns (uint256 sum) {
        uint256 value = _meterNow();
        sum = frozenTotal + _earnOwed(earns, block.timestamp) + _payerOwed(locks, value, block.timestamp);
        for (uint256 i; i < STRIKES; ++i) {
            Agg memory c = caps[strikeAt(i)];
            if (c.notional != 0) sum += _payerOwed(c, value, block.timestamp);
        }
    }

    function _earnOwed(EarnAgg memory a, uint256 at) internal pure returns (uint256) {
        return a.principal + (a.rate * at).saturatingSub(a.rateStart) / WAD;
    }

    function _payerOwed(Agg memory a, uint256 value, uint256 at) internal pure returns (uint256) {
        uint256 unearned = a.premiumRateMat.saturatingSub(a.premiumRate * at) / WAD;
        uint256 floating = a.units.mulDiv(value, UNIT).saturatingSub(a.notional);
        uint256 hurdle = (a.strikeRate * at).saturatingSub(a.strikeRateStart) / WAD;
        return unearned + floating.saturatingSub(hurdle);
    }

    function _book(Position memory p, bool add) internal {
        Bucket storage b = _buckets[p.maturity / 1 days];
        uint256 whole = uint256(p.maxPayout) + p.fee;
        if (p.kind == Kind.EARN) {
            uint256 r = uint256(p.notional) * p.rate / YEAR + uint256(p.fee) * WAD / (p.maturity - p.start);
            EarnAgg memory e = EarnAgg(p.notional, r, r * p.start);
            if (add) {
                _addEarn(earns, e);
                _addEarn(b.earn, e);
            } else {
                _subEarn(earns, e);
                _subEarn(b.earn, e);
            }
        } else {
            uint256 r = uint256(p.paid) * WAD / (p.maturity - p.start);
            uint256 k = uint256(p.notional) * p.strike / YEAR;
            Agg memory a = Agg(r, r * p.maturity, uint256(p.notional).mulDiv(UNIT, p.startIndex), p.notional, k, k * p.start);
            (Agg storage g, Agg storage h) = p.kind == Kind.LOCK ? (locks, b.lock) : (caps[p.strike], b.cap[p.strike]);
            if (add) {
                _add(g, a);
                _add(h, a);
            } else {
                _sub(g, a);
                _sub(h, a);
            }
        }
        if (add) {
            reserved += whole;
            openNotional[p.kind] += p.notional;
            ++b.count;
        } else {
            reserved -= whole;
            openNotional[p.kind] -= p.notional;
            --b.count;
        }
    }

    function _add(Agg storage g, Agg memory a) internal {
        g.premiumRate += a.premiumRate;
        g.premiumRateMat += a.premiumRateMat;
        g.units += a.units;
        g.notional += a.notional;
        g.strikeRate += a.strikeRate;
        g.strikeRateStart += a.strikeRateStart;
    }

    function _sub(Agg storage g, Agg memory a) internal {
        g.premiumRate -= a.premiumRate;
        g.premiumRateMat -= a.premiumRateMat;
        g.units -= a.units;
        g.notional -= a.notional;
        g.strikeRate -= a.strikeRate;
        g.strikeRateStart -= a.strikeRateStart;
    }

    function _addEarn(EarnAgg storage g, EarnAgg memory a) internal {
        g.principal += a.principal;
        g.rate += a.rate;
        g.rateStart += a.rateStart;
    }

    function _subEarn(EarnAgg storage g, EarnAgg memory a) internal {
        g.principal -= a.principal;
        g.rate -= a.rate;
        g.rateStart -= a.rateStart;
    }

    // ------------------------------------------------------------------ views

    function position(uint256 id) external view returns (Position memory) {
        _requireOwned(id);
        return _positions[id];
    }

    /// @notice A holder's positions from `from` on, for wallets and the site. Not for use on chain.
    function positionsOf(address owner, uint256 from, uint256 to)
        external
        view
        returns (uint256[] memory ids, Position[] memory list, uint256[] memory values)
    {
        if (to > nextId) to = nextId;
        uint256 n;
        for (uint256 i = from; i < to; ++i) {
            if (_ownerOf(i) == owner) ++n;
        }
        ids = new uint256[](n);
        list = new Position[](n);
        values = new uint256[](n);
        n = 0;
        for (uint256 i = from; i < to; ++i) {
            if (_ownerOf(i) != owner) continue;
            ids[n] = i;
            list[n] = _positions[i];
            if (block.timestamp >= _positions[i].maturity) {
                values[n] = settleValue(i);
            } else {
                try this.closeValue(i) returns (uint256 v) {
                    values[n] = v;
                } catch {}
            }
            ++n;
        }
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

    function setPaused(bool p) external {
        if (msg.sender != governor && !(p && msg.sender == guardian)) revert OnlyGovernor();
        paused = p;
        emit PausedSet(p);
    }

    function _setParams(Params memory p) internal {
        if (
            p.width < 0.02e18 || p.width > 0.2e18 || p.feeRate > 0.01e18 || p.feeShare > WAD || p.vol < 0.04e18 || p.vol > 0.3e18
                || p.ceiling != ceiling || ceiling < 0.2e18 || ceiling > 0.5e18 || uint256(p.maxUtil) * 5 / 4 > vault.exitUtil() || p.maxEarn > 0.15e18
                || p.minBorrow > 0.1e18
        ) revert OutOfBounds();
        params = p;
        emit ParamsSet(p);
    }
}
