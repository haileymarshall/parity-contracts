// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ITydroPool} from "./interfaces/ITydroPool.sol";

interface IBook {
    function roll() external;
    function liabilities() external view returns (uint256);
    function reserved() external view returns (uint256);
    function atRisk() external view returns (uint256);
}

/// @notice Holds every unit of money in one market and supplies it to Tydro. Depositors are the other side of every
///         position: they earn Tydro's supply rate plus the spread and fees, and they carry the rate risk.
contract ParityVault is ERC20, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint256 public constant WITHDRAW_DELAY = 1 days;
    /// @notice A withdrawal that is ready must be taken within this long, or asked for again. Otherwise people could ask
    ///         on day one and stay ready to jump out just before a loss.
    uint256 public constant CLAIM_WINDOW = 2 days;
    /// @notice What the vault gains when someone closes early reaches depositors evenly over this long, so nobody can
    ///         deposit a moment before to take it.
    uint256 public constant GAIN_PERIOD = 7 days;
    uint256 internal constant VIRTUAL_SHARES = 1e6;

    IERC20 public immutable asset;
    IERC20 public immutable aToken;
    ITydroPool public immutable pool;
    IBook public immutable book;
    /// @notice Most the vault takes from depositors. Fixed at deploy.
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
    }

    mapping(address => Request) public requests;
    /// @notice Payouts the token refused to deliver, waiting for `payOwed`. Not part of the vault's money.
    mapping(address => uint256) public owed;
    uint256 public totalOwed;
    uint256 internal _gain;
    uint256 internal _gainAt;
    uint256 internal _gainEnd;
    // Fewest shares there were during period number `_period`, each `settleTime` long, and during the one before it.
    uint256 internal _period;
    uint256 internal _low;
    uint256 internal _lowBefore;

    event Deposit(address indexed sender, address indexed receiver, uint256 assets, uint256 shares);
    event WithdrawRequested(address indexed owner, uint256 shares, uint256 readyAt);
    event WithdrawCancelled(address indexed owner, uint256 shares);
    event Withdraw(address indexed owner, uint256 assets, uint256 shares);
    event PaidInAToken(address indexed to, uint256 amount);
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

    constructor(IERC20Metadata asset_, IERC20 aToken_, ITydroPool pool_, IBook book_, uint256 depositCap_, uint256 exitUtil_, uint256 settleTime_)
        ERC20(string.concat("Parity ", asset_.symbol(), " Vault"), string.concat("p", asset_.symbol()))
    {
        asset = asset_;
        aToken = aToken_;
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
        return (aToken.balanceOf(address(this)) + asset.balanceOf(address(this))).saturatingSub(totalOwed);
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

    /// @notice Depositors' money that new positions can count on. `settled` has been here for days, and sets the price.
    ///         `staying` is the part of it that would be left if everyone waiting to leave had gone, and sets the limit.
    function backing() external view returns (uint256 settled, uint256 staying) {
        (uint256 low, uint256 before) = _lows();
        low = Math.min(low, before);
        settled = convertToAssets(low);
        staying = convertToAssets(Math.min(low, totalSupply() - balanceOf(address(this))));
    }

    function _lows() internal view returns (uint256 low, uint256 before) {
        low = totalSupply();
        if (settleTime == 0) return (low, low); // test networks only
        uint256 period = block.timestamp / settleTime;
        if (period == _period) return (_low, _lowBefore);
        before = period == _period + 1 ? _low : low; // nothing has changed since an older period
    }

    function _update(address from, address to, uint256 value) internal override {
        // Shares sent here by mistake could never be taken out again. A request moves them without coming through here.
        if (to == address(this)) revert NotHere();
        if (from != address(0) && to != address(0)) return super._update(from, to, value);
        (uint256 low, uint256 before) = _lows();
        super._update(from, to, value);
        if (settleTime != 0) (_period, _low, _lowBefore) = (block.timestamp / settleTime, Math.min(low, totalSupply()), before);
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
        // Every share is worthless until positions end: a newcomer would hand their money to whoever is owed it.
        if (total == 0 && totalSupply() != 0) revert FundsReserved();
        if (total + assets > depositCap) revert CapReached();
        shares = convertToShares(assets);
        if (shares == 0 || shares < minShares) revert Slippage();
        asset.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
        _invest();
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /// @notice Start a withdrawal. The shares keep earning, and keep carrying risk, until they are claimed.
    function requestWithdraw(uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        super._update(msg.sender, address(this), shares);
        Request storage r = requests[msg.sender];
        r.shares += uint128(shares);
        r.readyAt = uint40(block.timestamp + WITHDRAW_DELAY);
        emit WithdrawRequested(msg.sender, shares, r.readyAt);
    }

    function cancelWithdraw() external nonReentrant {
        uint256 shares = requests[msg.sender].shares;
        if (shares == 0) revert ZeroAmount();
        delete requests[msg.sender];
        _transfer(address(this), msg.sender, shares);
        emit WithdrawCancelled(msg.sender, shares);
    }

    /// @notice Finish a withdrawal at today's share price. Take part of it if the rest backs open positions.
    function claimWithdraw(uint256 shares, uint256 minAssets) external nonReentrant returns (uint256 assets) {
        Request storage r = requests[msg.sender];
        if (shares == 0 || shares > r.shares) revert ZeroAmount();
        if (block.timestamp < r.readyAt) revert NotReadyYet();
        if (block.timestamp > r.readyAt + CLAIM_WINDOW) revert TooLate();
        book.roll();
        // Nobody is left to share gains with, so the last to leave takes them.
        if (shares == totalSupply()) _gain = 0;
        assets = convertToAssets(shares);
        if (assets < minAssets) revert Slippage();
        if (assets > maxWithdrawable()) revert FundsReserved();
        r.shares -= uint128(shares);
        if (r.shares == 0) delete requests[msg.sender];
        _burn(address(this), shares);
        _pay(msg.sender, assets);
        emit Withdraw(msg.sender, assets, shares);
    }

    /// @notice The most that can leave now without touching money that backs open positions, or leaving those who stay
    ///         with more risk than `exitUtil` allows.
    function maxWithdrawable() public view returns (uint256) {
        return Math.min(freeAssets(), totalAssets().saturatingSub(book.atRisk().mulDiv(1e18, exitUtil, Math.Rounding.Ceil)));
    }

    function pay(address to, uint256 amount) external onlyBook {
        _pay(to, amount);
    }

    /// @notice Supply any waiting cash to Tydro. Anyone may call; it can only move money into the vault's own deposit.
    function invest() external {
        _invest();
    }

    function _invest() internal {
        uint256 amount = asset.balanceOf(address(this));
        // If Tydro is close to its supply cap, put in what fits. If it is full or paused, the money waits here instead
        // of blocking anyone.
        for (uint256 i; i < 4 && amount != 0; ++i) {
            try pool.supply(address(asset), amount, address(this), 0) {
                return;
            } catch {
                amount /= 4;
            }
        }
    }

    /// @notice Try again to deliver a payout the token refused before. Anyone may call.
    function payOwed(address to) external nonReentrant {
        uint256 amount = owed[to];
        if (amount == 0) revert ZeroAmount();
        owed[to] = 0;
        totalOwed -= amount;
        _pay(to, amount);
    }

    /// @dev Never reverts because of the recipient: one address the token refuses must not lock up everyone else.
    function _pay(address to, uint256 amount) internal {
        if (amount == 0) return;
        uint256 idle = asset.balanceOf(address(this));
        if (idle < amount) {
            try pool.withdraw(address(asset), amount - idle, address(this)) {}
            catch {
                // Tydro has no cash to give back: pay in Tydro's own deposit token, which is worth the same.
                if (idle != 0 && !asset.trySafeTransfer(to, idle)) _hold(to, idle);
                if (aToken.trySafeTransfer(to, amount - idle)) emit PaidInAToken(to, amount - idle);
                else _hold(to, amount - idle);
                return;
            }
        }
        if (!asset.trySafeTransfer(to, amount)) _hold(to, amount);
    }

    function _hold(address to, uint256 amount) internal {
        owed[to] += amount;
        totalOwed += amount;
        emit PaymentHeld(to, amount);
    }
}
