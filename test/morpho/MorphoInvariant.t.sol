// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "../Base.sol";
import {InvariantTest} from "../Invariant.t.sol";
import {RealMorpho} from "./RealMorpho.sol";
import {Market} from "../../src/interfaces/IMorpho.sol";

/// @dev The same random people, on the real Morpho, while others empty and fill its market.
contract MorphoInvariantTest is InvariantTest, RealMorpho {
    function setUp() public override {
        super.setUp();
        bytes4[] memory s = new bytes4[](2);
        s[0] = this.doBorrow.selector;
        s[1] = this.doLend.selector;
        targetSelector(FuzzSelector(address(this), s));
    }

    function deployLocal() internal override(Base, RealMorpho) {
        RealMorpho.deployLocal();
    }

    /// Half the time all of the cash goes.
    function doBorrow(uint256 a) public {
        if (a % 2 == 0) return drain();
        uint256 most = idle();
        if (most == 0) return;
        vm.prank(borrower);
        MORPHO.borrow(mp, bound(a, 1, most), 0, borrower, borrower);
    }

    function doLend(uint256 a, bool back) public {
        MORPHO.accrueInterest(mp);
        Market memory m = MORPHO.market(id);
        if (back) {
            refill(bound(a, 1, m.totalBorrowAssets / 2));
        } else {
            vm.prank(whale);
            MORPHO.supply(mp, bound(a, 1, 50_000_000e6), 0, whale, "");
        }
    }

    function _held(address who) internal view override returns (uint256) {
        return usd.balanceOf(who) + pool.balanceOf(who);
    }

    function _slack() internal pure override returns (uint256) {
        return 2;
    }

    /// Morpho holds for the pool exactly what the pool says it holds for everyone.
    function invariant_sharesAddUp() public view {
        (uint256 held,,) = MORPHO.position(id, address(pool));
        assertEq(held, pool.totalShares());
        uint256 sum = pool.sharesOf(address(vault)) + pool.sharesOf(alice) + pool.sharesOf(bob) + pool.sharesOf(lp) + pool.sharesOf(sink);
        assertEq(held, sum);
    }
}
