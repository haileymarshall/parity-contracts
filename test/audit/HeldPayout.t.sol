// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20, IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {MorphoPool} from "src/MorphoPool.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ParityBook, IRenderer} from "src/ParityBook.sol";
import {ParityVault} from "src/ParityVault.sol";
import {IMorpho, Market, MarketParams} from "src/interfaces/IMorpho.sol";

contract Usd is ERC20("USD", "USD") {
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// One market that counts interest with Morpho's own sums, at a flat 4% a year, and can write off part of its loans.
contract MiniMorpho {
    uint256 constant RATE = uint256(0.04e18) / 365 days;
    Usd immutable usd;
    Market m;
    mapping(address => uint256) public supplyShares;

    constructor(Usd usd_) {
        usd = usd_;
        m = Market(390_000_000e6, 390_000_000e12, 351_000_000e6, 351_000_000e12, uint128(block.timestamp), 0);
    }

    function idToMarketParams(bytes32) external view returns (MarketParams memory) {
        return MarketParams(address(usd), address(1), address(2), address(this), 0.915e18);
    }

    function market(bytes32) external view returns (Market memory) {
        return m;
    }

    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        return RATE;
    }

    function accrue() public {
        uint256 dt = block.timestamp - m.lastUpdate;
        if (dt == 0) return;
        uint256 x = RATE * dt;
        uint256 x2 = x * x / 2e18;
        uint128 interest = uint128(uint256(m.totalBorrowAssets) * (x + x2 + x2 * x / 3e18) / 1e18);
        m.totalBorrowAssets += interest;
        m.totalSupplyAssets += interest;
        m.lastUpdate = uint128(block.timestamp);
    }

    function supply(MarketParams memory, uint256 assets, uint256, address onBehalf, bytes memory) external returns (uint256, uint256 shares) {
        accrue();
        shares = assets * (m.totalSupplyShares + 1e6) / (m.totalSupplyAssets + 1);
        supplyShares[onBehalf] += shares;
        m.totalSupplyShares += uint128(shares);
        m.totalSupplyAssets += uint128(assets);
        usd.transferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function withdraw(MarketParams memory, uint256 assets, uint256 shares, address onBehalf, address receiver) external returns (uint256, uint256) {
        require(msg.sender == onBehalf, "unauthorized");
        accrue();
        if (assets != 0) shares = (assets * (m.totalSupplyShares + 1e6) + m.totalSupplyAssets) / (m.totalSupplyAssets + 1);
        else assets = shares * (m.totalSupplyAssets + 1) / (m.totalSupplyShares + 1e6);
        supplyShares[onBehalf] -= shares;
        m.totalSupplyShares -= uint128(shares);
        m.totalSupplyAssets -= uint128(assets);
        require(m.totalBorrowAssets <= m.totalSupplyAssets, "insufficient liquidity");
        usd.transfer(receiver, assets);
        return (assets, shares);
    }

    /// What Morpho does when a liquidation leaves a loan with no collateral: lenders share the loss.
    function writeOff(uint256 part) external {
        accrue();
        uint128 assets = uint128(uint256(m.totalBorrowAssets) * part / 1e18);
        m.totalBorrowShares -= uint128(uint256(m.totalBorrowShares) * part / 1e18);
        m.totalBorrowAssets -= assets;
        m.totalSupplyAssets -= assets;
    }
}

contract HeldPayoutTest is Test {
    Usd usd;
    MiniMorpho morpho;
    MorphoPool pool;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address sink = makeAddr("sink");

    function setUp() public {
        vm.warp(1_798_600_000);
        usd = new Usd();
        morpho = new MiniMorpho(usd);
        usd.mint(address(morpho), 39_000_000e6); // the idle cash
        pool = new MorphoPool(IMorpho(address(morpho)), bytes32(uint256(1)));
        oracle = new RateOracle(pool, 6 hours, 0);
        // The settings of script/DeployMainnet.s.sol.
        ParityBook.Params memory p = ParityBook.Params({
            width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18,
            maxEarn: 0.045e18, minBorrow: 0.04e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6
        });
        book = new ParityBook(IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 250_000e6, makeAddr("gov"), makeAddr("guard"), sink, IRenderer(address(0)), p);
        vault = book.vault();
        oracle.poke(address(usd));
        for (uint256 i; i < 8; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        address[3] memory who = [lp, alice, bob];
        for (uint256 i; i < 3; ++i) {
            usd.mint(who[i], 250_000e6);
            vm.startPrank(who[i]);
            usd.approve(address(book), type(uint256).max);
            usd.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
    }

    function held() internal view returns (uint256) {
        return pool.balanceOf(address(vault)) + usd.balanceOf(address(vault));
    }

    function test_firstComerIsPaidFromWhatIsLeft() public {
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        skip(1);
        vm.prank(alice);
        (uint256 a, ParityBook.Quote memory qa) = book.open(ParityBook.Kind.EARN, 7 days, 200_000e6, 0, 0, type(uint256).max, 0, alice);
        skip(1);
        vm.prank(bob);
        (uint256 b, ParityBook.Quote memory qb) = book.open(ParityBook.Kind.EARN, 7 days, 50_000e6, 0, 0, type(uint256).max, 0, bob);
        assertApproxEqAbs(held(), 500_000e6, 2_000); // two seconds of interest

        morpho.writeOff(0.7e18); // 70% of the loans, 63% of what was lent
        uint256 left = held();
        emit log_named_decimal_uint("vault holds after the write-off", left, 6);
        emit log_named_decimal_uint("owed to alice at maturity", qa.maxPayout, 6);
        emit log_named_decimal_uint("owed to bob at maturity", qb.maxPayout, 6);
        assertLt(left, qa.maxPayout);
        assertGt(left, qb.maxPayout);

        for (uint256 i; i < 32; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
        }
        left = held();
        // Alice is first. She is owed more than is left, so she should get what is left.
        uint256 aliceHad = usd.balanceOf(alice);
        uint256 bobHad = usd.balanceOf(bob);
        book.settle(a);
        uint256 aliceGot = usd.balanceOf(alice) + pool.balanceOf(alice) - aliceHad;
        emit log_named_decimal_uint("alice, first, received", aliceGot, 6);
        emit log_named_decimal_uint("alice still owed", vault.owed(alice), 6);
        // Bob comes second and is paid in full.
        book.settle(b);
        emit log_named_decimal_uint("bob, second, received", usd.balanceOf(bob) + pool.balanceOf(bob) - bobHad, 6);
        vault.payOwed(alice);
        aliceGot = usd.balanceOf(alice) + pool.balanceOf(alice) - aliceHad;
        emit log_named_decimal_uint("alice after payOwed", aliceGot, 6);
        emit log_named_decimal_uint("left in the vault, out of anyone's reach", held(), 6);
        assertEq(book.reserved(), 0);
        assertGt(aliceGot, 0, "the first to settle got nothing");
        assertTrue(vault.owed(alice) == 0 || held() < 1e6, "money stays in the vault while a payout is owed");
    }
}
