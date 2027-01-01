// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "../Base.sol";
import {MorphoCode} from "./MorphoCode.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {MorphoPool} from "../../src/MorphoPool.sol";
import {RateOracle} from "../../src/RateOracle.sol";
import {ParityBook, IRenderer} from "../../src/ParityBook.sol";
import {PositionRenderer} from "../../src/PositionRenderer.sol";
import {IMorpho, MarketParams, Market} from "../../src/interfaces/IMorpho.sol";
import {TestStable} from "../../src/testnet/TestPool.sol";

interface IMorphoFull is IMorpho {
    function enableIrm(address) external;
    function enableLltv(uint256) external;
    function setFee(MarketParams memory, uint256) external;
    function setFeeRecipient(address) external;
    function createMarket(MarketParams memory) external;
    function supplyCollateral(MarketParams memory, uint256, address, bytes memory) external;
    function borrow(MarketParams memory, uint256, uint256, address, address) external returns (uint256, uint256);
    function repay(MarketParams memory, uint256, uint256, address, bytes memory) external returns (uint256, uint256);
    function liquidate(MarketParams memory, address, uint256, uint256, bytes memory) external returns (uint256, uint256);
    function accrueInterest(MarketParams memory) external;
    function position(bytes32, address) external view returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);
}

contract Price {
    uint256 public price = 1e36;

    function set(uint256 p) external {
        price = p;
    }
}

/// @dev Morpho and its rate model as they run on Robinhood Chain, with a market the size of the real one.
abstract contract RealMorpho is Base {
    IMorphoFull constant MORPHO = IMorphoFull(MorphoCode.MORPHO);
    address whale = makeAddr("whale");
    address borrower = makeAddr("borrower");
    address keeper = makeAddr("keeper");
    TestStable coll;
    Price price;
    MarketParams mp;
    bytes32 id;
    MorphoPool pool;

    function deployMarket() internal {
        vm.warp(1_798_600_000);
        vm.etch(MorphoCode.MORPHO, MorphoCode.MORPHO_CODE);
        vm.etch(MorphoCode.IRM, MorphoCode.IRM_CODE);
        vm.store(MorphoCode.MORPHO, bytes32(0), bytes32(uint256(uint160(address(this))))); // the owner
        usd = new TestStable("Test USD", "tUSD", address(this));
        coll = new TestStable("Test collateral", "tC", address(this));
        price = new Price();
        mp = MarketParams(address(usd), address(coll), address(price), MorphoCode.IRM, 0.915e18);
        id = keccak256(abi.encode(mp));
        MORPHO.enableIrm(MorphoCode.IRM);
        MORPHO.enableLltv(0.915e18);
        MORPHO.createMarket(mp);
        address[3] memory who = [whale, borrower, keeper];
        for (uint256 i; i < 3; ++i) {
            usd.mint(who[i], 10_000_000_000e6);
            coll.mint(who[i], 10_000_000_000e6);
            vm.startPrank(who[i]);
            usd.approve(address(MORPHO), type(uint256).max);
            coll.approve(address(MORPHO), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(whale);
        MORPHO.supply(mp, 390_000_000e6, 0, whale, "");
        vm.startPrank(borrower);
        MORPHO.supplyCollateral(mp, 5_000_000_000e6, borrower, "");
        MORPHO.borrow(mp, 351_000_000e6, 0, borrower, borrower);
        vm.stopPrank();
        pool = new MorphoPool(MORPHO, id);
    }

    function deployLocal() internal virtual override {
        deployMarket();
        oracle = new RateOracle(pool, 6 hours, anchorDays());
        book = new ParityBook(IERC20Metadata(address(usd)), IERC20(address(pool)), oracle, 10_000_000e6, gov, guard, sink, IRenderer(new PositionRenderer()), defaults());
        vault = book.vault();
        oracle.poke(address(usd));
        for (uint256 i; i < 8; ++i) {
            skip(1 hours);
            oracle.poke(address(usd));
        }
        address[4] memory who = [lp, alice, bob, address(this)];
        for (uint256 i; i < 4; ++i) {
            fund(who[i], 50_000_000e6);
            vm.prank(who[i]);
            usd.approve(address(pool), type(uint256).max);
        }
    }

    /// Nothing opens in a second in which Morpho was already used, by the vault or by anyone else.
    function openAs(address who, ParityBook.Kind k, uint256 term, uint256 n, uint256 strike)
        internal
        virtual
        override
        returns (uint256, ParityBook.Quote memory)
    {
        if (MORPHO.market(id).lastUpdate == block.timestamp) skip(1);
        return super.openAs(who, k, term, n, strike);
    }

    function idle() internal view returns (uint256) {
        return usd.balanceOf(address(MORPHO));
    }

    /// Everyone's cash is lent out: nothing can be withdrawn.
    function drain() internal {
        MORPHO.accrueInterest(mp);
        Market memory m = MORPHO.market(id);
        vm.prank(borrower);
        MORPHO.borrow(mp, m.totalSupplyAssets - m.totalBorrowAssets, 0, borrower, borrower);
    }

    function refill(uint256 amount) internal {
        vm.prank(borrower);
        MORPHO.repay(mp, amount, 0, borrower, "");
    }
}
