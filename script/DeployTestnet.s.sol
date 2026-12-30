// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {RateOracle} from "../src/RateOracle.sol";
import {ParityBook} from "../src/ParityBook.sol";
import {ParityVault} from "../src/ParityVault.sol";
import {ParityOrders} from "../src/ParityOrders.sol";
import {ParityToken} from "../src/ParityToken.sol";
import {BurnAuction} from "../src/BurnAuction.sol";
import {PositionRenderer} from "../src/PositionRenderer.sol";
import {TestTydro, TestStable} from "../src/testnet/TestTydro.sol";
import {ParityFaucet} from "../src/testnet/ParityFaucet.sol";

/// @notice Everything, on Ink Sepolia, with a stand-in for Tydro.
contract DeployTestnet is Script {
    uint256 constant WINDOW = 30 minutes; // 24 hours on mainnet
    uint256 constant SEED = 1_000_000e6;

    function run() external {
        require(block.chainid == 763373, "Ink Sepolia only");
        vm.startBroadcast();
        address me = msg.sender;

        address[] memory proposers = new address[](1);
        proposers[0] = me;
        address[] memory executors = new address[](1); // address(0): anyone may execute once the wait is over
        TimelockController timelock = new TimelockController(48 hours, proposers, executors, address(0));

        ParityToken token = new ParityToken(me);
        ParityFaucet faucet = new ParityFaucet(token);
        token.transfer(address(faucet), 100_000_000e18);

        string[3] memory names = ["Test USDT0", "Test USDG", "Test USDC"];
        string[3] memory symbols = ["tUSDT0", "tUSDG", "tUSDC"];
        TestTydro tydro = new TestTydro();
        address[] memory fees = new address[](3);
        for (uint256 i; i < 3; ++i) {
            fees[i] = address(new TestStable(names[i], symbols[i], address(tydro)));
        }
        BurnAuction auction = new BurnAuction(token, 1_000_000e18, fees);
        RateOracle oracle = new RateOracle(tydro, WINDOW, 0);
        PositionRenderer renderer = new PositionRenderer();

        // Close to what Tydro's three markets paid and charged in late December 2026.
        uint64[3] memory supplyRate = [uint64(0.0343e18), 0.021e18, 0.0326e18];
        uint64[3] memory borrowRate = [uint64(0.0405e18), 0.0635e18, 0.063e18];
        ParityBook[] memory books = new ParityBook[](3);
        string memory markets = "m";
        string memory list;
        for (uint256 i; i < 3; ++i) {
            TestStable s = TestStable(fees[i]);
            address a = tydro.list(address(s), supplyRate[i], borrowRate[i], 0.12e18, uint40(i * 61 hours));
            books[i] = new ParityBook(
                IERC20Metadata(address(s)), IERC20(a), oracle, 25_000_000e6, address(timelock), me, address(auction), renderer,
                ParityBook.Params({width: 0.03e18, feeRate: 0.002e18, feeShare: 0.5e18, vol: 0.04e18, headroom: 0.2e18, maxUtil: 0.8e18, maxEarn: 0.08e18, minBorrow: 0.02e18, maxLock: 2_000_000e6, maxDeposit: 2_000_000e6, maxCap: 2_000_000e6})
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
        vm.serializeAddress(j, "tydro", address(tydro));
        vm.serializeAddress(j, "oracle", address(oracle));
        vm.serializeAddress(j, "orders", address(orders));
        vm.serializeAddress(j, "renderer", address(renderer));
        vm.writeJson(vm.serializeString(j, "markets", list), vm.envOr("OUT", string("./deployments/ink-sepolia.json")));
    }
}
