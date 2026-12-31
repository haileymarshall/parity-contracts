// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ParityBook, IRenderer} from "src/ParityBook.sol";
import {ParityVault} from "src/ParityVault.sol";
import {ILendingPool} from "src/interfaces/ILendingPool.sol";

contract CatchUpTok is ERC20 {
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
contract CatchUpPool is ILendingPool {
    CatchUpTok public immutable usdc;
    CatchUpTok public immutable aTok;
    uint256 public bIdx = 1.05e27;
    uint256 public sIdx = 1.03e27;
    uint256 public bRate = 0.063e18;
    uint256 public sRate = 0.045e18;
    uint256 public last;

    constructor(CatchUpTok u) {
        usdc = u;
        aTok = new CatchUpTok("aUSDC");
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

/// After a silence of more than 100 days anyone may call `RateOracle.catchUp` before the book is rolled. It must not change
/// what an open position is worth compared with rolling directly (`poke`): same Morpho, same readings, same block.
contract CatchUpPayoutTest is Test {
    CatchUpTok usdc;
    CatchUpPool pool;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");

    function _hours(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            skip(1 hours);
            oracle.poke(address(usdc));
            if (address(book) != address(0)) book.roll();
        }
    }

    function setUp() public {
        vm.warp(1_798_761_600 + 12 hours);
        usdc = new CatchUpTok("USDC");
        pool = new CatchUpPool(usdc);
        usdc.mint(address(pool), 10_000_000e6);
        oracle = new RateOracle(pool, 24 hours, 7); // as DeployOracle
        oracle.poke(address(usdc));
        _hours(24 * 9);
        ParityBook.Params memory p = ParityBook.Params({ // as on mainnet
            width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18, maxEarn: 0.045e18,
            minBorrow: 0.06e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6
        });
        book = new ParityBook(
            IERC20Metadata(address(usdc)), IERC20(address(pool.aTok())), oracle, 250_000e6, address(this), address(this), address(0xFEE), IRenderer(address(0)), p
        );
        vault = book.vault();
        usdc.mint(lp, 250_000e6);
        usdc.mint(alice, 100_000e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(250_000e6, lp, 0);
        vm.stopPrank();
        _hours(24 * 8); // the deposit settles
    }

    function test_catchUpDoesNotChangeWhatAPositionIsWorth() public {
        vm.startPrank(alice);
        usdc.approve(address(book), type(uint256).max);
        (uint256 id,) = book.open(ParityBook.Kind.LOCK, 180 days, 100_000e6, 0, 10e18, type(uint256).max, 0, alice);
        vm.stopPrank();
        _hours(24);
        pool.set(0.15e18, 0.1e18); // Morpho's admins move the flat rate from 6.3% to 15%, below the 20% ceiling
        skip(130 days + 3 hours); // nobody calls anything

        uint256 snap = vm.snapshotState();
        // World A: the book is rolled directly; `rollTo` pokes the oracle, which records every missed midnight.
        book.roll();
        uint256 meterPoke = book.meterNow();
        uint256 closePoke = book.closeValue(id);
        uint256 lpPoke = vault.totalAssets();
        vm.revertToState(snap);

        // World B: the same block, but someone calls the permissionless `catchUp` once first.
        oracle.catchUp(address(usdc));
        book.roll();
        uint256 meterCatchUp = book.meterNow();
        uint256 closeCatchUp = book.closeValue(id);
        uint256 lpCatchUp = vault.totalAssets();

        emit log_named_decimal_uint("meter, poke only     ", meterPoke, 27);
        emit log_named_decimal_uint("meter, catchUp first ", meterCatchUp, 27);
        emit log_named_decimal_uint("closeValue, poke only    ", closePoke, 6);
        emit log_named_decimal_uint("closeValue, catchUp first", closeCatchUp, 6);
        emit log_named_decimal_uint("depositors, poke only    ", lpPoke, 6);
        emit log_named_decimal_uint("depositors, catchUp first", lpCatchUp, 6);

        assertApproxEqRel(meterCatchUp, meterPoke, 1e9, "catchUp changed the meter"); // 1e-9
        assertApproxEqAbs(closeCatchUp, closePoke, 1e6, "catchUp changed what the position pays"); // 1 USDC
    }
}
