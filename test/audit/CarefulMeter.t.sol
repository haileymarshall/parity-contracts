// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ParityBook, IRenderer} from "src/ParityBook.sol";
import {ParityVault} from "src/ParityVault.sol";
import {ILendingPool} from "src/interfaces/ILendingPool.sol";

contract LateTok is ERC20 {
    address public immutable boss;

    constructor(string memory s) ERC20(s, s) {
        boss = msg.sender;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function burn(address from, uint256 a) external {
        require(msg.sender == boss);
        _burn(from, a);
    }
}

/// Stand-in for Morpho with a flat rate that its admins can change: indexes grow in a straight line between changes.
contract LatePool is ILendingPool {
    LateTok public immutable usdc;
    LateTok public immutable aTok;
    uint256 public bIdx = 1.05e27;
    uint256 public sIdx = 1.03e27;
    uint256 public bRate = 0.063e18;
    uint256 public sRate = 0.045e18;
    uint256 public last;

    constructor(LateTok u) {
        usdc = u;
        aTok = new LateTok("aUSDC");
        last = block.timestamp;
    }

    function _b() internal view returns (uint256) {
        return bIdx + bIdx * bRate * (block.timestamp - last) / 365 days / 1e18;
    }

    function _s() internal view returns (uint256) {
        return sIdx + sIdx * sRate * (block.timestamp - last) / 365 days / 1e18;
    }

    function set(uint256 b, uint256 s) external {
        (bIdx, sIdx, last) = (_b(), _s(), block.timestamp);
        (bRate, sRate) = (b, s);
    }

    function supply(address, uint256 amount, address onBehalfOf, uint16) external {
        usdc.transferFrom(msg.sender, address(this), amount);
        aTok.mint(onBehalfOf, amount);
    }

    function withdraw(address, uint256 amount, address to) external returns (uint256) {
        aTok.burn(msg.sender, amount);
        usdc.transfer(to, amount);
        return amount;
    }

    function getReserveNormalizedIncome(address) external view returns (uint256) {
        return _s();
    }

    function getReserveNormalizedVariableDebt(address) external view returns (uint256) {
        return _b();
    }

    function getReserveData(address) external view returns (ReserveData memory d) {
        d.currentLiquidityRate = uint128(sRate * 1e9);
        d.currentVariableBorrowRate = uint128(bRate * 1e9);
        d.aTokenAddress = address(aTok);
    }
}


contract LateBook is ParityBook {
    constructor(IERC20Metadata a, IERC20 at, RateOracle o, Params memory p)
        ParityBook(a, at, o, 250_000e6, msg.sender, msg.sender, address(0xFEE), IRenderer(address(0)), p)
    {}

    /// The meter that positions ending on a late-fixed midnight settle on.
    function careful() external view returns (uint256) {
        return _careful.value;
    }
}

/// Positions that end on a midnight fixed late settle on the "careful" meter. It is meant to be the cautious one, so it must
/// never stand above the main meter, which values every position that goes on and every liability until that midnight.
contract CarefulAboveMeterTest is Test {
    LateTok usdc;
    LatePool pool;
    RateOracle oracle;
    LateBook book;

    function setUp() public {
        vm.warp(1_798_761_600 + 12 hours);
        usdc = new LateTok("USDC");
        pool = new LatePool(usdc);
        oracle = new RateOracle(pool, 24 hours, 7);
        oracle.poke(address(usdc));
        for (uint256 i; i < 24 * 9; ++i) {
            skip(1 hours);
            oracle.poke(address(usdc));
        }
        ParityBook.Params memory p = ParityBook.Params({
            width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18, maxEarn: 0.045e18,
            minBorrow: 0.06e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6
        });
        book = new LateBook(IERC20Metadata(address(usdc)), IERC20(address(pool.aTok())), oracle, p);
    }

    /// Sixty steps: Morpho's flat rate is set somewhere between 1% and 60%, between 1 and 71 hours pass, and then somebody
    /// calls either `oracle.poke` or `book.roll`. Nothing else happens.
    function test_carefulMeterNeverStandsAboveTheMeter() public {
        uint256 seed = 41240392176199211793525636534720695332739291889854200375;
        uint256 worst;
        for (uint256 i; i < 60; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 r = seed % 5 == 0 ? 0.2e18 + (seed >> 8) % 0.4e18 : 0.01e18 + (seed >> 8) % 0.2e18;
            pool.set(r, r / 2);
            uint256 gap = (seed >> 64) % 4 == 0 ? 1 hours + (seed >> 96) % 70 hours : 1 hours + (seed >> 96) % 12 hours;
            skip(gap);
            if ((seed >> 160) % 3 == 0) {
                oracle.poke(address(usdc));
                continue;
            }
            book.roll();
            (uint104 m,,) = book.meter();
            uint256 c = book.careful();
            if (c > m && c - m > worst) {
                worst = c - m;
                emit log_named_uint("step", i);
                emit log_named_uint("  rate set before this step (WAD)", r);
                emit log_named_uint("  hours since the previous step", gap / 1 hours);
                emit log_named_uint("  hours after midnight", block.timestamp % 1 days / 1 hours);
                emit log_named_decimal_uint("  meter        ", m, 27);
                emit log_named_decimal_uint("  careful meter", c, 27);
            }
        }
        assertLt(worst, 1e12, "careful meter above the main meter (1e27 = 1.0)");
    }
}
