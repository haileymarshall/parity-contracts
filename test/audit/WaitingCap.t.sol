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

/// One market that counts interest with Morpho's own sums, at a flat 4% a year.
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
}


/// The deposit cap counts money that is waiting to leave, though no position can be sold against it.
/// One deposit of the whole cap, asked back in the same block and never claimed, stops deposits and new positions for good.
contract WaitingCapTest is Test {
    Usd usd;
    MiniMorpho morpho;
    MorphoPool pool;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address squatter = makeAddr("squatter");
    address lp = makeAddr("lp");
    address trader = makeAddr("trader");
    address direct = makeAddr("direct");

    function setUp() public {
        vm.warp(1_798_600_000);
        usd = new Usd();
        morpho = new MiniMorpho(usd);
        usd.mint(address(morpho), 39_000_000e6); // the idle cash
        pool = new MorphoPool(IMorpho(address(morpho)), bytes32(uint256(1)));
        oracle = new RateOracle(pool, 24 hours, 7); // as DeployOracle
        oracle.poke(address(usd));
        // The settings and the cap of script/DeployMainnet.s.sol.
        ParityBook.Params memory p = ParityBook.Params({
            width: 0.1e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.08e18, ceiling: 0.2e18, maxUtil: 0.4e18,
            maxEarn: 0.045e18, minBorrow: 0.04e18, maxLock: 500_000e6, maxDeposit: 250_000e6, maxCap: 500_000e6
        });
        book = new ParityBook(IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 250_000e6, makeAddr("gov"), makeAddr("guard"), makeAddr("sink"), IRenderer(address(0)), p);
        vault = book.vault();
        address[4] memory who = [squatter, lp, trader, direct];
        for (uint256 i; i < 4; ++i) {
            usd.mint(who[i], 250_000e6);
            vm.startPrank(who[i]);
            usd.approve(address(book), type(uint256).max);
            usd.approve(address(vault), type(uint256).max);
            usd.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    function test_waitingMoneyMustNotFillTheCap() public {
        // Launch day: the whole cap, and a request to leave in the same block. It is never claimed and never renewed.
        vm.startPrank(squatter);
        vault.deposit(250_000e6, squatter, 0);
        vault.requestWithdraw(vault.balanceOf(squatter));
        vm.stopPrank();
        vm.prank(direct);
        pool.supply(address(usd), 250_000e6, direct, 0); // the same money lent to Morpho directly, to compare

        for (uint256 i; i < 120; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
        }
        // 30 days later: the oracle has its week, and any money that stayed would have settled four times over.
        emit log_named_decimal_uint("vault.totalAssets", vault.totalAssets(), 6);
        emit log_named_decimal_uint("vault.backing", vault.backing(), 6);
        emit log_named_decimal_uint("the squatter's waiting shares are worth", vault.convertToAssets(vault.balanceOf(address(vault))), 6);
        emit log_named_decimal_uint("the same money lent to Morpho directly", pool.balanceOf(direct), 6);
        assertEq(vault.backing(), 0);

        // Nothing can be sold: there is no money that counts.
        vm.prank(trader);
        vm.expectRevert(ParityBook.VaultFull.selector);
        book.open(ParityBook.Kind.LOCK, 7 days, 10e6, 0, type(uint256).max, type(uint256).max, 0, trader);

        // And nobody can bring money that would count: one USDG is already over the cap.
        vm.prank(lp);
        try vault.deposit(1e6, lp, 0) {}
        catch (bytes memory err) {
            assertEq(bytes4(err), ParityVault.CapReached.selector);
            fail("money that waits to leave, and backs nothing, fills the deposit cap: nobody else can deposit");
        }
    }
}
