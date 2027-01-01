// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ILendingPool} from "./interfaces/ILendingPool.sol";
import {IIrm, IMorpho, Market, MarketParams} from "./interfaces/IMorpho.sol";

/// @notice One Morpho market behind the calls Parity makes, and the receipt for money in it. No owner, no settings, no fee.
/// @dev    Morpho counts deposits in shares that cannot be sent to someone else. So this contract holds the position, keeps the
///         shares of each depositor, and lets them be passed on: when Morpho has no cash to give back, the vault pays with
///         them, and whoever got them calls `withdraw` once there is cash again. `balanceOf` is in the asset and grows with
///         interest. There are no approvals: only an owner moves their own.
contract MorphoPool is ILendingPool, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using SafeCast for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant YEAR = 365 days;
    // Morpho counts every market as if it held this much more, which fixes the first share price at a millionth.
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    IMorpho public immutable morpho;
    bytes32 public immutable marketId;
    address public immutable asset;
    address public immutable collateral;
    address public immutable priceOracle;
    address public immutable irm;
    uint256 public immutable lltv;
    uint8 public immutable decimals;

    /// @notice Morpho supply shares of each depositor.
    mapping(address => uint256) public sharesOf;
    uint256 public totalShares;

    event Transfer(address indexed from, address indexed to, uint256 value);

    error NoMarket();
    error WrongAsset();
    error NoReceiver();
    error NotEnough();

    constructor(IMorpho morpho_, bytes32 marketId_) {
        MarketParams memory p = morpho_.idToMarketParams(marketId_);
        if (p.loanToken == address(0) || p.irm == address(0)) revert NoMarket();
        morpho = morpho_;
        marketId = marketId_;
        asset = p.loanToken;
        collateral = p.collateralToken;
        priceOracle = p.oracle;
        irm = p.irm;
        lltv = p.lltv;
        decimals = IERC20Metadata(p.loanToken).decimals();
        IERC20(p.loanToken).forceApprove(address(morpho_), type(uint256).max);
    }

    modifier only(address asset_) {
        if (asset_ != asset) revert WrongAsset();
        _;
    }

    // ------------------------------------------------------------------ money

    function supply(address asset_, uint256 amount, address onBehalfOf, uint16) external nonReentrant only(asset_) {
        if (onBehalfOf == address(0)) revert NoReceiver();
        IERC20(asset_).safeTransferFrom(msg.sender, address(this), amount);
        (, uint256 shares) = morpho.supply(_params(), amount, 0, address(this), "");
        sharesOf[onBehalfOf] += shares;
        totalShares += shares;
        emit Transfer(address(0), onBehalfOf, amount);
    }

    /// @notice Take money out of Morpho. The largest number there is takes everything.
    function withdraw(address asset_, uint256 amount, address to) external nonReentrant only(asset_) returns (uint256) {
        uint256 have = sharesOf[msg.sender];
        uint256 shares;
        if (amount == type(uint256).max) (amount, shares) = morpho.withdraw(_params(), 0, have, address(this), to);
        else (amount, shares) = morpho.withdraw(_params(), amount, 0, address(this), to);
        // Morpho checks only what this contract holds in all. What this depositor holds is checked here.
        if (shares > have) revert NotEnough();
        sharesOf[msg.sender] = have - shares;
        totalShares -= shares;
        emit Transfer(msg.sender, address(0), amount);
        return amount;
    }

    // ------------------------------------------------------------------ receipt

    function name() external view returns (string memory) {
        return string.concat("Parity ", IERC20Metadata(asset).symbol(), " in Morpho");
    }

    function symbol() external view returns (string memory) {
        return string.concat("m", IERC20Metadata(asset).symbol());
    }

    function totalSupply() external view returns (uint256) {
        return _toAssets(totalShares);
    }

    /// @notice What someone's deposit is worth now, interest included.
    function balanceOf(address who) external view returns (uint256) {
        return _toAssets(sharesOf[who]);
    }

    /// @notice Pass on `amount` of the asset, rounded up to whole shares.
    function transfer(address to, uint256 amount) external returns (bool) {
        if (to == address(0)) revert NoReceiver();
        (Market memory m,) = _market();
        uint256 shares = amount.mulDiv(m.totalSupplyShares + VIRTUAL_SHARES, m.totalSupplyAssets + VIRTUAL_ASSETS, Math.Rounding.Ceil);
        uint256 have = sharesOf[msg.sender];
        if (shares > have) revert NotEnough();
        sharesOf[msg.sender] = have - shares;
        sharesOf[to] += shares;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    // ------------------------------------------------------------------ rates

    /// @notice Worth of a supply share, in RAY. Falls when Morpho writes off a loan.
    function getReserveNormalizedIncome(address asset_) external view only(asset_) returns (uint256) {
        (Market memory m,) = _market();
        return _index(m.totalSupplyAssets, m.totalSupplyShares);
    }

    /// @notice What a borrow share owes, in RAY. Morpho's rounding can make it fall by a hair.
    function getReserveNormalizedVariableDebt(address asset_) external view only(asset_) returns (uint256) {
        (Market memory m,) = _market();
        return _index(m.totalBorrowAssets, m.totalBorrowShares);
    }

    /// @notice Only the fields that mean something here. Rates are yearly, before compounding, in RAY: the average since Morpho last
    ///         counted interest, for the amounts lent and borrowed now.
    /// @dev    Morpho lends its cash for the length of one call for free, so within one transaction anyone can set these rates to
    ///         what suits them. Doing so leaves a trace: Morpho has then counted interest this very second. `configuration` says so
    ///         with the bit that means frozen in Aave, and no new position opens until the next second. Nothing else looks at it.
    function getReserveData(address asset_) external view only(asset_) returns (ReserveData memory d) {
        (Market memory m, uint256 rate) = _market();
        d.liquidityIndex = _index(m.totalSupplyAssets, m.totalSupplyShares).toUint128();
        d.variableBorrowIndex = _index(m.totalBorrowAssets, m.totalBorrowShares).toUint128();
        rate *= YEAR * 1e9;
        d.currentVariableBorrowRate = rate.toUint128();
        if (m.totalSupplyAssets != 0) {
            d.currentLiquidityRate = (rate.mulDiv(m.totalBorrowAssets, m.totalSupplyAssets) * (WAD - m.fee) / WAD).toUint128();
        }
        d.lastUpdateTimestamp = uint40(m.lastUpdate);
        if (m.lastUpdate == block.timestamp) d.configuration = 1 << 57;
        d.aTokenAddress = address(this);
        d.interestRateStrategyAddress = irm;
    }

    // ------------------------------------------------------------------ Morpho

    function _params() internal view returns (MarketParams memory) {
        return MarketParams(asset, collateral, priceOracle, irm, lltv);
    }

    function _index(uint256 assets, uint256 shares) internal pure returns (uint256) {
        return (assets + VIRTUAL_ASSETS).mulDiv(RAY * VIRTUAL_SHARES, shares + VIRTUAL_SHARES);
    }

    function _toAssets(uint256 shares) internal view returns (uint256) {
        (Market memory m,) = _market();
        return shares.mulDiv(m.totalSupplyAssets + VIRTUAL_ASSETS, m.totalSupplyShares + VIRTUAL_SHARES);
    }

    /// @dev The market as it would be if Morpho counted interest up to now, with exactly its own sums (`_accrueInterest`), and
    ///      the borrow rate a second that they use. `lastUpdate` stays as Morpho has it.
    function _market() internal view returns (Market memory m, uint256 rate) {
        m = morpho.market(marketId);
        rate = IIrm(irm).borrowRateView(_params(), m);
        uint256 dt = block.timestamp - m.lastUpdate;
        if (dt == 0) return (m, rate);
        uint256 x = rate * dt;
        uint256 x2 = x * x / (2 * WAD);
        uint256 interest = uint256(m.totalBorrowAssets) * (x + x2 + x2 * x / (3 * WAD)) / WAD;
        m.totalBorrowAssets = (m.totalBorrowAssets + interest).toUint128();
        m.totalSupplyAssets = (m.totalSupplyAssets + interest).toUint128();
        if (m.fee != 0) {
            uint256 fee = interest * m.fee / WAD;
            fee = fee.mulDiv(m.totalSupplyShares + VIRTUAL_SHARES, m.totalSupplyAssets - fee + VIRTUAL_ASSETS);
            m.totalSupplyShares = (m.totalSupplyShares + fee).toUint128();
        }
    }
}
