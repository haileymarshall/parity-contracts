// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @notice Protocol fees land here and can leave only one way: someone gives up PARITY for them, for good. It goes to an address
///         nobody has the key of, so any plain token will do. The price of the whole
///         pot falls in a straight line over an epoch, down to `MIN_PRICE`, so the first person who finds it worth it takes
///         it. If it is never worth that much, it waits and grows.
///         No owner, no exchange, no slippage to sandwich.
contract BurnAuction is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant EPOCH = 3 days;
    uint256 public constant MIN_PRICE = 1_000e18;
    uint256 public constant MIN_START = 2_000e18;
    uint256 public constant MAX_START = 1_000_000_000e18;

    /// @notice Where burned tokens go. Nobody can move them from there.
    address public constant BURNED = 0x000000000000000000000000000000000000dEaD;

    IERC20 public immutable token;
    uint256 public epoch;
    uint256 public startPrice;
    uint256 public startTime;
    uint256 public totalBurned;
    /// @notice Tokens that fees arrive in. Only taking one of these restarts the price.
    mapping(address => bool) public isFee;

    event Bought(address indexed buyer, uint256 indexed epoch, uint256 burned, address[] assets, uint256[] amounts);

    error EpochMoved();
    error TooExpensive(uint256 price);
    error NotAFee();
    error NothingToBuy();

    constructor(IERC20 token_, uint256 startPrice_, address[] memory fees) {
        token = token_;
        startPrice = startPrice_;
        startTime = block.timestamp;
        for (uint256 i; i < fees.length; ++i) {
            isFee[fees[i]] = true;
        }
    }

    function price() public view returns (uint256) {
        uint256 age = block.timestamp - startTime;
        uint256 line = age >= EPOCH ? 0 : startPrice * (EPOCH - age) / EPOCH;
        return line < MIN_PRICE ? MIN_PRICE : line;
    }

    /// @notice Burn `price()` PARITY and take all of the listed fee tokens held here.
    function buy(address[] calldata assets, address to, uint256 epoch_, uint256 maxPrice) external nonReentrant returns (uint256 paid) {
        if (epoch_ != epoch) revert EpochMoved();
        paid = price();
        if (paid > maxPrice) revert TooExpensive(paid);
        uint256 next = paid * 2;
        startPrice = next < MIN_START ? MIN_START : next > MAX_START ? MAX_START : next;
        startTime = block.timestamp;
        ++epoch;
        totalBurned += paid;
        token.safeTransferFrom(msg.sender, BURNED, paid);
        uint256 got;
        uint256[] memory amounts = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            if (assets[i] == address(token)) revert NotAFee();
            amounts[i] = IERC20(assets[i]).balanceOf(address(this));
            IERC20(assets[i]).safeTransfer(to, amounts[i]);
            if (isFee[assets[i]]) got += amounts[i];
        }
        // An empty purchase, or one of a worthless token, would restart the price for free.
        if (got == 0) revert NothingToBuy();
        emit Bought(msg.sender, epoch_, paid, assets, amounts);
    }
}
