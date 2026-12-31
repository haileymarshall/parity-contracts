// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ParityBook} from "./ParityBook.sol";
import {RateOracle} from "./RateOracle.sol";

/// @notice Limit orders: name a rate, leave the money here, and the position opens when the rate gets there.
///         No owner and no fee. Whoever runs an order earns the tip its maker offered.
contract ParityOrders is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    struct Order {
        address maker;
        ParityBook book;
        ParityBook.Kind kind;
        uint32 term;
        uint40 expiry;
        uint128 notional;
        uint64 strike;
        uint64 limitRate;
        uint128 escrow; // most the position may cost
        uint128 tip;
        uint128 minPayout; // least the position must be able to pay
    }

    mapping(address book => bool) public isBook;
    Order[] internal _orders;

    event Placed(uint256 indexed id, address indexed maker, address indexed book, Order order);
    event Filled(uint256 indexed id, address indexed maker, uint256 positionId, uint256 rate, uint256 cost);
    event Cancelled(uint256 indexed id, address indexed maker);

    error UnknownBook();
    error BadOrder();
    error Gone();
    error NotMaker();
    error Expired();
    error RatePushed();

    constructor(ParityBook[] memory books) {
        for (uint256 i; i < books.length; ++i) {
            isBook[address(books[i])] = true;
        }
    }

    function place(
        ParityBook book,
        ParityBook.Kind kind,
        uint32 term,
        uint40 expiry,
        uint128 notional,
        uint64 strike,
        uint64 limitRate,
        uint128 escrow,
        uint128 tip,
        uint128 minPayout
    ) external nonReentrant returns (uint256 id) {
        if (!isBook[address(book)]) revert UnknownBook();
        bool capShape = kind == ParityBook.Kind.CAP ? book.isStrike(strike) : strike == 0;
        if (!book.isTerm(term) || expiry <= block.timestamp || notional < book.minNotional() || escrow == 0 || limitRate == 0 || !capShape) {
            revert BadOrder();
        }
        if (kind == ParityBook.Kind.EARN && escrow != notional) revert BadOrder();
        id = _orders.length;
        Order memory o = Order(msg.sender, book, kind, term, expiry, notional, strike, limitRate, escrow, tip, minPayout);
        _orders.push(o);
        book.asset().safeTransferFrom(msg.sender, address(this), uint256(escrow) + tip);
        emit Placed(id, msg.sender, address(book), o);
    }

    /// @notice Open the position if the rate allows. Reverts otherwise, so it can be simulated for free.
    function fill(uint256 id) external nonReentrant returns (uint256 positionId) {
        Order memory o = _take(id);
        if (block.timestamp > o.expiry) revert Expired();
        IERC20 asset = o.book.asset();
        o.book.roll();
        _checkRate(o.book.oracle(), address(asset), o.kind);
        asset.forceApprove(address(o.book), o.escrow);
        ParityBook.Quote memory q;
        (positionId, q) = o.book.open(o.kind, o.term, o.notional, o.strike, o.limitRate, o.escrow, o.minPayout, o.maker);
        asset.forceApprove(address(o.book), 0);
        if (q.cost < o.escrow) asset.safeTransfer(o.maker, o.escrow - q.cost);
        if (o.tip != 0) asset.safeTransfer(msg.sender, o.tip);
        emit Filled(id, o.maker, positionId, q.rate, q.cost);
    }

    /// @dev Whoever fills an order picks the moment, and Morpho's rate right now can be moved for the length of one transaction.
    ///      So an order waits while that rate is over 5% worse for its maker than both averages.
    function _checkRate(RateOracle oracle, address asset, ParityBook.Kind kind) internal view {
        (uint256 supplyNow, uint256 borrowNow) = oracle.spot(asset);
        (, uint256 supply, uint256 borrow) = oracle.average(asset);
        if (oracle.anchorDays() != 0) {
            (uint256 s, uint256 b) = oracle.anchor(asset);
            (supply, borrow) = (Math.min(supply, s), Math.max(borrow, b));
        }
        if (kind == ParityBook.Kind.EARN ? supplyNow * 100 < supply * 95 : borrowNow * 95 > borrow * 100) revert RatePushed();
    }

    /// @notice Take the money back. The maker can at any time; anyone can return it to the maker once it has expired.
    function cancel(uint256 id) external nonReentrant {
        Order memory o = _take(id);
        if (msg.sender != o.maker && block.timestamp <= o.expiry) revert NotMaker();
        o.book.asset().safeTransfer(o.maker, uint256(o.escrow) + o.tip);
        emit Cancelled(id, o.maker);
    }

    function _take(uint256 id) internal returns (Order memory o) {
        if (id >= _orders.length) revert Gone();
        o = _orders[id];
        if (o.maker == address(0)) revert Gone();
        delete _orders[id];
    }

    function count() external view returns (uint256) {
        return _orders.length;
    }

    /// @notice Orders `from` to `to`; filled and cancelled ones come back empty.
    function list(uint256 from, uint256 to) external view returns (Order[] memory out) {
        if (to > _orders.length) to = _orders.length;
        if (from > to) from = to;
        out = new Order[](to - from);
        for (uint256 i = from; i < to; ++i) {
            out[i - from] = _orders[i];
        }
    }
}
