// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ILendingPool} from "../interfaces/ILendingPool.sol";

/// @notice TESTNET ONLY. A stablecoin with no value that anyone can claim once a day.
contract TestStable is ERC20 {
    uint256 public constant FAUCET = 10_000e6;
    address public immutable minter;
    mapping(address => uint256) public nextClaim;

    error TooSoon(uint256 at);
    error OnlyMinter();

    constructor(string memory n, string memory s, address minter_) ERC20(n, s) {
        minter = minter_;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function claim() external {
        if (block.timestamp < nextClaim[msg.sender]) revert TooSoon(nextClaim[msg.sender]);
        nextClaim[msg.sender] = block.timestamp + 1 days;
        _mint(msg.sender, FAUCET);
    }

    function mint(address to, uint256 a) external {
        if (msg.sender != minter && msg.sender != TestPool(minter).deployer()) revert OnlyMinter();
        _mint(to, a);
    }
}

/// @notice TESTNET ONLY. The interest-bearing deposit token of the stand-in pool.
contract TestReceipt {
    TestPool public immutable pool;
    address public immutable underlying;
    mapping(address => uint256) public scaled;

    event Transfer(address indexed from, address indexed to, uint256 value);

    constructor(address u) {
        pool = TestPool(msg.sender);
        underlying = u;
    }

    function balanceOf(address a) public view returns (uint256) {
        return scaled[a] * pool.getReserveNormalizedIncome(underlying) / 1e27;
    }

    function add(address to, uint256 amount) external {
        require(msg.sender == address(pool));
        scaled[to] += amount * 1e27 / pool.getReserveNormalizedIncome(underlying);
        emit Transfer(address(0), to, amount);
    }

    function remove(address from, uint256 amount) external {
        require(msg.sender == address(pool));
        _sub(from, amount);
        emit Transfer(from, address(0), amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        scaled[to] += _sub(msg.sender, amount);
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function _sub(address from, uint256 amount) internal returns (uint256 s) {
        uint256 i = pool.getReserveNormalizedIncome(underlying);
        s = (amount * 1e27 + i - 1) / i;
        if (s > scaled[from] && s - scaled[from] <= 2) s = scaled[from];
        scaled[from] -= s;
    }
}

/// @notice TESTNET ONLY. Stands in for `MorphoPool` and the market behind it: same calls, same index maths, with
///         rates that wander the way real ones do. It creates its own test interest out of thin air.
contract TestPool is ILendingPool {
    struct Reserve {
        TestReceipt receipt;
        uint64 supplyBase; // WAD a year
        uint64 borrowBase;
        uint64 swing; // WAD: 0.3e18 moves the rate 30% either way
        uint40 start;
        uint40 phase;
    }

    address public immutable deployer = msg.sender;
    mapping(address => Reserve) public reserves;
    address[] public assets;

    function list(address asset, uint64 supplyBase, uint64 borrowBase, uint64 swing, uint40 phase) external returns (address) {
        require(msg.sender == deployer && address(reserves[asset].receipt) == address(0) && swing <= 0.5e18);
        TestReceipt a = new TestReceipt(asset);
        reserves[asset] = Reserve(a, supplyBase, borrowBase, swing, uint40(block.timestamp), phase);
        assets.push(asset);
        return address(a);
    }

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        ERC20(asset).transferFrom(msg.sender, address(this), amount);
        reserves[asset].receipt.add(onBehalfOf, amount);
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        reserves[asset].receipt.remove(msg.sender, amount);
        uint256 have = ERC20(asset).balanceOf(address(this));
        if (have < amount) TestStable(asset).mint(address(this), amount - have);
        ERC20(asset).transfer(to, amount);
        return amount;
    }

    /// @dev Height of a triangle wave in [-1e18, 1e18], and the area under it since time zero.
    function _wave(uint256 t, uint256 period) internal pure returns (int256 height, int256 area) {
        uint256 half = period / 2;
        uint256 x = t % period;
        uint256 y = x < half ? x : period - x; // 0..half
        height = int256(2e18 * y / half) - 1e18;
        // whole periods cancel out; inside one, integrate the line
        int256 up = int256(1e18 * y * y / half) - int256(1e18 * y);
        area = x < half ? up : -up;
    }

    function _swing(uint256 t) internal pure returns (int256 height, int256 area) {
        (int256 h1, int256 a1) = _wave(t, 9 days);
        (int256 h2, int256 a2) = _wave(t, 38 hours);
        return ((2 * h1 + h2) / 3, (2 * a1 + a2) / 3);
    }

    function _index(address asset, bool borrow) internal view returns (uint256) {
        Reserve storage r = reserves[asset];
        uint256 base = borrow ? r.borrowBase : r.supplyBase;
        uint256 t0 = uint256(r.start) + r.phase;
        uint256 t1 = block.timestamp + r.phase;
        (, int256 a0) = _swing(t0);
        (, int256 a1) = _swing(t1);
        int256 grown = int256((t1 - t0) * 1e18) + (a1 - a0) * int256(uint256(r.swing)) / 1e18;
        return 1e27 + uint256(grown) * base / 365 days / 1e9;
    }

    function _rate(address asset, bool borrow) internal view returns (uint256) {
        Reserve storage r = reserves[asset];
        (int256 h,) = _swing(block.timestamp + r.phase);
        uint256 base = borrow ? r.borrowBase : r.supplyBase;
        return base * uint256(1e18 + h * int256(uint256(r.swing)) / 1e18) / 1e18;
    }

    function getReserveNormalizedIncome(address asset) external view returns (uint256) {
        return _index(asset, false);
    }

    function getReserveNormalizedVariableDebt(address asset) external view returns (uint256) {
        return _index(asset, true);
    }

    function getReserveData(address asset) external view returns (ReserveData memory d) {
        d.liquidityIndex = uint128(_index(asset, false));
        d.variableBorrowIndex = uint128(_index(asset, true));
        d.currentLiquidityRate = uint128(_rate(asset, false) * 1e9);
        d.currentVariableBorrowRate = uint128(_rate(asset, true) * 1e9);
        d.lastUpdateTimestamp = uint40(block.timestamp);
        d.aTokenAddress = address(reserves[asset].receipt);
    }
}
