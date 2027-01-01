// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ILendingPool} from "./interfaces/ILendingPool.sol";

interface IBook {
    function roll() external;
    function liabilities() external view returns (uint256);
    function reserved() external view returns (uint256);
    function atRisk() external view returns (uint256);
}

/// @notice Holds every unit of money in one market and supplies it to Morpho. Depositors are the other side of every
///         position: they earn Morpho's supply rate plus the spread and fees, and they carry the rate risk.
contract ParityVault is ERC20, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using SafeCast for uint256;

    uint256 public constant WITHDRAW_DELAY = 1 days;
    /// @notice A withdrawal that is ready must be taken within this long, or asked for again. Otherwise people could ask
    ///         on day one and stay ready to jump out just before a loss.
    uint256 public constant CLAIM_WINDOW = 2 days;
    /// @notice What the vault gains when someone closes early reaches depositors evenly over this long, so nobody can
    ///         deposit a moment before to take it.
    uint256 public constant GAIN_PERIOD = 7 days;
    /// @notice Depositors' money that has to stay for every unit that belongs to positions, such as the amount of a fixed
    ///         deposit, in WAD. All of it is lent out in Morpho, and when Morpho writes off a loan depositors carry the loss on both.
    uint256 public constant COVER = 0.1e18;
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant ROUNDING = 2;
    uint256 internal constant DUST = 100; // what many roundings can add up to

    IERC20 public immutable asset;
    IERC20 public immutable receipt;
    ILendingPool public immutable pool;
    IBook public immutable book;
    /// @notice Most the vault takes from depositors, not counting what waits to leave. Fixed at deploy.
    uint256 public immutable depositCap;
    /// @notice Nobody can withdraw past the point where this share of the money that stays stands behind positions.
    ///         Fixed at deploy, a little above the level where new positions are refused. Without it, someone could make the
    ///         vault look large for a day, sell it risk priced for that size, and leave the others holding it.
    uint256 public immutable exitUtil;
    /// @notice Money counts towards the price of new positions once it has been here for one to two of these. Fixed at deploy.
    uint256 public immutable settleTime;
    uint8 internal immutable _decimals;

    struct Request {
        uint128 shares;
        uint40 readyAt;
        uint128 old; // those of them that had been here for days when they asked
    }

    /// @dev Shares that came during period number `period`, and during the one before it. A period is `_span()` long, so shares
    ///      stop being fresh after one to two of them.
    struct Fresh {
        uint32 period;
        uint112 late;
        uint112 early;
    }

    mapping(address => Request) public requests;
    /// @notice Payouts that could not be made in the asset yet, waiting for `payOwed`: the token refused, Morpho had no cash, or the
    ///         vault held too little. Not part of the vault's money.
    mapping(address => uint256) public owed;
    uint256 public totalOwed;
    uint256 internal _gain;
    uint256 internal _gainAt;
    uint256 internal _gainEnd;
    mapping(address => Fresh) internal _freshOf;
    Fresh internal _freshAll;
    uint256 internal _oldWaiting; // sum of `old` over all requests

    event Deposit(address indexed sender, address indexed receiver, uint256 assets, uint256 shares);
    event WithdrawRequested(address indexed owner, uint256 shares, uint256 readyAt);
    event WithdrawCancelled(address indexed owner, uint256 shares);
    event Withdraw(address indexed owner, uint256 assets, uint256 shares);
    event PaidInReceipt(address indexed to, uint256 amount);
    event PaymentHeld(address indexed to, uint256 amount);

    error OnlyBook();
    error ZeroAmount();
    error CapReached();
    error Slippage();
    error NotReadyYet();
    error TooLate();
    error FundsReserved();
    error NoExit();
    error NotHere();

    constructor(IERC20Metadata asset_, IERC20 receipt_, ILendingPool pool_, IBook book_, uint256 depositCap_, uint256 exitUtil_, uint256 settleTime_)
        ERC20(string.concat("Parity ", asset_.symbol(), " Vault"), string.concat("p", asset_.symbol()))
    {
        asset = asset_;
        receipt = receipt_;
        pool = pool_;
        book = book_;
        depositCap = depositCap_;
        if (exitUtil_ == 0) revert NoExit();
        exitUtil = exitUtil_;
        settleTime = settleTime_;
        _decimals = asset_.decimals() + 6;
        IERC20(asset_).forceApprove(address(pool_), type(uint256).max);
    }

    modifier onlyBook() {
        if (msg.sender != address(book)) revert OnlyBook();
        _;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    /// @notice Everything held, including money owed to position holders.
    function grossAssets() public view returns (uint256) {
        return _held().saturatingSub(totalOwed);
    }

    function _held() internal view returns (uint256) {
        return receipt.balanceOf(address(this)) + asset.balanceOf(address(this));
    }

    /// @notice What belongs to depositors: gross assets less everything accrued to position holders, and less recent
    ///         gains that have not been shared out yet.
    function totalAssets() public view returns (uint256) {
        return grossAssets().saturatingSub(book.liabilities() + pendingGain());
    }

    /// @notice Gains from early closes still to be shared out.
    function pendingGain() public view returns (uint256) {
        return block.timestamp >= _gainEnd ? 0 : _gain * (_gainEnd - block.timestamp) / (_gainEnd - _gainAt);
    }

    /// @notice Depositors' money that new positions can count on, for their price and for the limit: it has been here for days
    ///         and is not waiting to leave.
    function backing() external view returns (uint256) {
        if (settleTime == 0) return convertToAssets(totalSupply() - balanceOf(address(this))); // test networks only
        return convertToAssets(_settled());
    }

    /// @dev Shares that are neither fresh nor waiting to leave.
    function _settled() internal view returns (uint256) {
        Fresh memory f = _aged(_freshAll);
        return totalSupply() - balanceOf(address(this)) - f.late - f.early;
    }

    function _span() internal view returns (uint256) {
        return settleTime == 0 ? GAIN_PERIOD / 2 : settleTime;
    }

    function _aged(Fresh memory f) internal view returns (Fresh memory) {
        uint32 period = uint32(block.timestamp / _span());
        if (f.period == period) return f;
        return Fresh(period, 0, f.period + 1 == period ? f.late : 0);
    }

    function _addFresh(address to, uint256 late, uint256 early) internal {
        Fresh memory f = _aged(_freshOf[to]);
        _freshOf[to] = Fresh(f.period, (f.late + late).toUint112(), (f.early + early).toUint112());
    }

    /// @dev Take shares from someone, the newest first.
    function _takeFresh(address from, uint256 shares) internal returns (uint256 late, uint256 early) {
        Fresh memory f = _aged(_freshOf[from]);
        late = Math.min(shares, f.late);
        early = Math.min(shares - late, f.early);
        _freshOf[from] = Fresh(f.period, uint112(f.late - late), uint112(f.early - early));
    }

    function _update(address from, address to, uint256 value) internal override {
        // Shares sent here by mistake could never be taken out again. A request moves them without coming through here.
        if (to == address(this)) revert NotHere();
        if (to != address(0)) {
            if (from == address(0) || from == address(this)) {
                // New money, or money that was about to leave: it starts over.
                _addFresh(to, value, 0);
                Fresh memory f = _aged(_freshAll);
                _freshAll = Fresh(f.period, (f.late + value).toUint112(), f.early);
            } else if (value <= balanceOf(from)) {
                (uint256 late, uint256 early) = _takeFresh(from, value);
                _addFresh(to, late, early);
            }
        }
        super._update(from, to, value);
    }

    function shareGain(uint256 amount) external onlyBook {
        // What was already on its way keeps its own pace: the new end is the average of both, weighted by amount.
        uint256 pending = pendingGain();
        uint256 left = pending == 0 ? 0 : _gainEnd - block.timestamp;
        _gain = pending + amount;
        _gainAt = block.timestamp;
        _gainEnd = block.timestamp + (pending * left + amount * GAIN_PERIOD) / _gain;
    }

    /// @notice Money not set aside for the largest possible payout of every open position.
    function freeAssets() public view returns (uint256) {
        return grossAssets().saturatingSub(book.reserved());
    }

    /// @notice Shares for a deposit made now. A newcomer pays for gains still to be shared out, so they gain nothing from
    ///         work done before they came. For the first days their shares can be worth slightly less than they paid.
    function convertToShares(uint256 assets) public view returns (uint256) {
        return assets.mulDiv(totalSupply() + VIRTUAL_SHARES, totalAssets() + pendingGain() + 1);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return shares.mulDiv(totalAssets() + 1, totalSupply() + VIRTUAL_SHARES);
    }

    function deposit(uint256 assets, address receiver, uint256 minShares) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();
        book.roll();
        uint256 total = totalAssets();
        // Every share is worthless until positions end, or less is here than positions may be owed: a newcomer would hand their money
        // to whoever is owed it. When nothing is owed, worthless shares are only dust someone left behind.
        uint256 due = totalOwed + book.reserved();
        if (due > DUST && ((total == 0 && totalSupply() != 0) || _held() + DUST < due)) revert FundsReserved();
        _checkCap(assets);
        shares = convertToShares(assets);
        if (shares == 0 || shares < minShares) revert Slippage();
        asset.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
        _invest();
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /// @dev Money that waits to leave does not count: it backs nothing, and would keep others out for as long as it likes.
    function _checkCap(uint256 more) internal view {
        if (convertToAssets(totalSupply() - balanceOf(address(this))) + more > depositCap) revert CapReached();
    }

    /// @notice Start a withdrawal. The shares keep earning, and keep carrying risk, until they are claimed. New positions stop
    ///         counting on them at once. Ask with zero to renew a withdrawal that was not taken in time: its shares keep their
    ///         age, and it takes another day.
    function requestWithdraw(uint256 shares) external nonReentrant {
        if (shares == 0 && requests[msg.sender].shares == 0) revert ZeroAmount();
        super._update(msg.sender, address(this), shares);
        (uint256 late, uint256 early) = _takeFresh(msg.sender, shares);
        Fresh memory f = _aged(_freshAll);
        _freshAll = Fresh(f.period, uint112(f.late - late), uint112(f.early - early));
        uint256 old = shares - late - early;
        _oldWaiting += old;
        Request storage r = requests[msg.sender];
        r.shares += uint128(shares);
        r.old += uint128(old);
        r.readyAt = uint40(block.timestamp + WITHDRAW_DELAY);
        emit WithdrawRequested(msg.sender, shares, r.readyAt);
    }

    /// @notice Stay after all, if there is still room. To new positions the shares are new money again. Not before the day is over:
    ///         asking and staying at once would keep money new for ever, holding a place that others could have used.
    function cancelWithdraw() external nonReentrant {
        uint256 shares = requests[msg.sender].shares;
        if (shares == 0) revert ZeroAmount();
        if (block.timestamp < requests[msg.sender].readyAt) revert NotReadyYet();
        _oldWaiting -= requests[msg.sender].old;
        delete requests[msg.sender];
        _transfer(address(this), msg.sender, shares);
        _checkCap(0);
        emit WithdrawCancelled(msg.sender, shares);
    }

    /// @notice Finish a withdrawal at today's share price. Take part of it if the rest backs open positions. Shares that had
    ///         been here for days also take their part of gains still to be shared out. Newer ones leave theirs to the others, or
    ///         a visit of a day could collect it.
    function claimWithdraw(uint256 shares, uint256 minAssets) external nonReentrant returns (uint256 assets) {
        Request storage r = requests[msg.sender];
        if (shares == 0 || shares > r.shares) revert ZeroAmount();
        if (block.timestamp < r.readyAt) revert NotReadyYet();
        if (block.timestamp > r.readyAt + CLAIM_WINDOW) revert TooLate();
        book.roll();
        uint256 old = Math.min(shares, r.old);
        r.old -= uint128(old);
        _oldWaiting -= old;
        assets = convertToAssets(shares);
        uint256 pending = pendingGain();
        if (pending != 0) {
            // When only new money is left there is nobody with an older claim.
            uint256 gain = pending.mulDiv(_settled() + _oldWaiting == 0 ? shares : old, totalSupply());
            (_gain, _gainAt) = (pending - gain, block.timestamp);
            assets += gain;
        }
        if (assets < minAssets) revert Slippage();
        if (assets > maxWithdrawable()) revert FundsReserved();
        r.shares -= uint128(shares);
        if (r.shares == 0) delete requests[msg.sender];
        _burn(address(this), shares);
        _pay(msg.sender, assets, true);
        emit Withdraw(msg.sender, assets, shares);
    }

    /// @notice The most that can leave now without touching money that backs open positions, or leaving those who stay
    ///         with more risk than `exitUtil` and `COVER` allow.
    function maxWithdrawable() public view returns (uint256) {
        return Math.min(freeAssets(), totalAssets().saturatingSub(_mustStay()));
    }

    /// @notice Whether positions are covered: their largest payouts by what is here, and their risks by what depositors own.
    ///         The book asks after every new one.
    function covers() external view returns (bool) {
        return grossAssets() + ROUNDING >= book.reserved() && totalAssets() >= _mustStay();
    }

    /// @dev What depositors must leave here: enough for the rate risk, and for a part of what belongs to positions.
    function _mustStay() internal view returns (uint256) {
        return book.atRisk().mulDiv(1e18, exitUtil, Math.Rounding.Ceil) + book.liabilities().mulDiv(COVER, 1e18);
    }

    /// @dev Anyone can settle a position for its holder, and choose a moment when Morpho has no cash. So this pays in the asset or
    ///      keeps the money for them.
    function pay(address to, uint256 amount) external onlyBook {
        _pay(to, amount, false);
    }

    /// @notice Supply any waiting cash to Morpho. Anyone may call; it can only move money into the vault's own deposit.
    function invest() external {
        _invest();
    }

    function _invest() internal {
        uint256 amount = asset.balanceOf(address(this));
        // If the pool takes only part of it, put in what fits. If it takes nothing, the money waits here instead of
        // blocking anyone.
        for (uint256 i; i < 4 && amount != 0; ++i) {
            try pool.supply(address(asset), amount, address(this), 0) {
                return;
            } catch {
                amount /= 4;
            }
        }
    }

    /// @notice Try again to deliver a payout that could not be made before, or as much of it as there is. Anyone may call. When
    ///         Morpho has no cash, whoever is owed can call it themselves and take the deposit in Morpho instead.
    function payOwed(address to) external nonReentrant {
        uint256 amount = owed[to];
        if (amount == 0) revert ZeroAmount();
        owed[to] = 0;
        totalOwed -= amount;
        _pay(to, amount, msg.sender == to);
    }

    /// @dev Never reverts because of the recipient: one address the token refuses must not lock up everyone else. Pays what there is
    ///      and holds the rest.
    /// @param receipts Whether a deposit in Morpho will do when it has no cash to give back.
    function _pay(address to, uint256 amount, bool receipts) internal {
        if (amount == 0) return;
        uint256 cash = Math.min(amount, asset.balanceOf(address(this)));
        uint256 more = Math.min(amount - cash, receipt.balanceOf(address(this)));
        if (more != 0) {
            try pool.withdraw(address(asset), more, address(this)) {
                cash += more;
            } catch {
                // Its new owner can take it out of the pool as soon as there is cash.
                if (receipts && receipt.trySafeTransfer(to, more)) {
                    amount -= more;
                    emit PaidInReceipt(to, more);
                }
            }
        }
        if (cash != 0 && asset.trySafeTransfer(to, cash)) amount -= cash;
        if (amount != 0) _hold(to, amount);
    }

    function _hold(address to, uint256 amount) internal {
        owed[to] += amount;
        totalOwed += amount;
        emit PaymentHeld(to, amount);
    }
}
