// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityBook} from "../src/ParityBook.sol";
import {ParityVault} from "../src/ParityVault.sol";
import {ParityOrders} from "../src/ParityOrders.sol";
import {ParityTimelock} from "../src/ParityTimelock.sol";
import {ParityToken} from "../src/testnet/ParityToken.sol";
import {BurnAuction} from "../src/BurnAuction.sol";
import {PositionRenderer} from "../src/PositionRenderer.sol";
import {TestPool, TestStable} from "../src/testnet/TestPool.sol";
import {ParityFaucet} from "../src/testnet/ParityFaucet.sol";

/// @notice Everything, on a private chain on your own computer, with a stand-in for Morpho.
contract DeployLocal is Script {
    uint256 constant WINDOW = 30 minutes; // 24 hours on mainnet
    uint256 constant SEED = 1_000_000e6;

    function run() external {
        require(block.chainid == 46630, "local only");
        vm.startBroadcast();
        address me = msg.sender;

        ParityTimelock timelock = new ParityTimelock(me);

        ParityToken token = new ParityToken(me);
        ParityFaucet faucet = new ParityFaucet(token);
        token.transfer(address(faucet), 100_000_000e18);

        string[1] memory names = ["Test USDG"];
        string[1] memory symbols = ["tUSDG"];
        TestPool lender = new TestPool();
        address[] memory fees = new address[](1);
        for (uint256 i; i < 1; ++i) {
            fees[i] = address(new TestStable(names[i], symbols[i], address(lender)));
        }
        BurnAuction auction = new BurnAuction(IERC20(address(token)), 1_000_000e18, fees);
        RateOracle oracle = new RateOracle(lender, WINDOW, 0);
        PositionRenderer renderer = new PositionRenderer();

        // Close to what the Morpho market paid and charged in late December 2026.
        uint64[1] memory supplyRate = [uint64(0.0355e18)];
        uint64[1] memory borrowRate = [uint64(0.0396e18)];
        ParityBook[] memory books = new ParityBook[](1);
        string memory markets = "m";
        string memory list;
        for (uint256 i; i < 1; ++i) {
            TestStable s = TestStable(fees[i]);
            address a = lender.list(address(s), supplyRate[i], borrowRate[i], 0.12e18, uint40(i * 61 hours));
            books[i] = new ParityBook(
                IERC20Metadata(address(s)), IERC20(a), oracle, 25_000_000e6, address(timelock), me, address(auction), renderer,
                ParityBook.Params({width: 0.03e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.04e18, ceiling: 0.25e18, maxUtil: 0.8e18, maxEarn: 0.08e18, minBorrow: 0.02e18, maxLock: 2_000_000e6, maxDeposit: 2_000_000e6, maxCap: 2_000_000e6})
            );
            oracle.poke(address(s));
            ParityVault v = books[i].vault();
            s.mint(me, SEED);
            s.approve(address(v), SEED);
            v.deposit(SEED, me, 0);
            string memory k = symbols[i];
            vm.serializeAddress(k, "asset", address(s));
            vm.serializeAddress(k, "book", address(books[i]));
            list = vm.serializeString(markets, k, vm.serializeAddress(k, "vault", address(v)));
        }
        ParityOrders orders = new ParityOrders(books);
        vm.stopBroadcast();

        string memory j = "d";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeUint(j, "block", block.number);
        vm.serializeAddress(j, "timelock", address(timelock));
        vm.serializeAddress(j, "token", address(token));
        vm.serializeAddress(j, "auction", address(auction));
        vm.serializeAddress(j, "faucet", address(faucet));
        vm.serializeAddress(j, "pool", address(lender));
        vm.serializeAddress(j, "oracle", address(oracle));
        vm.serializeAddress(j, "orders", address(orders));
        vm.serializeAddress(j, "renderer", address(renderer));
        vm.writeJson(vm.serializeString(j, "markets", list), vm.envOr("OUT", string("./deployments/local.json")));
    }
}
