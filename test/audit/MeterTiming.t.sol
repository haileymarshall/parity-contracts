// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Metadata, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {RateOracle} from "src/RateOracle.sol";
import {ParityBook, IRenderer} from "src/ParityBook.sol";
import {ParityVault} from "src/ParityVault.sol";
import {ILendingPool} from "src/interfaces/ILendingPool.sol";

contract Usd is ERC20("USD Coin", "USDC") {
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

contract AToken {
    Pool public immutable pool;
    mapping(address => uint256) public scaled;

    constructor() {
        pool = Pool(msg.sender);
    }

    function balanceOf(address a) public view returns (uint256) {
        return scaled[a] * pool.income() / 1e27;
    }

    function add(address to, uint256 amount) external {
        require(msg.sender == address(pool));
        scaled[to] += amount * 1e27 / pool.income();
    }

    function remove(address from, uint256 amount) external {
        require(msg.sender == address(pool));
        _sub(from, amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        scaled[to] += _sub(msg.sender, amount);
        return true;
    }

    function _sub(address from, uint256 amount) internal returns (uint256 s) {
        uint256 i = pool.income();
        s = (amount * 1e27 + i - 1) / i;
        if (s > scaled[from] && s - scaled[from] <= 2) s = scaled[from];
        scaled[from] -= s;
    }
}

/// A stand-in for Morpho whose rates are set by hand, as Morpho's admins set them. Indexes grow in a straight line
/// between changes.
contract Pool is ILendingPool {
    Usd public immutable usd;
    AToken public immutable receipt;
    uint256 public borrowRate;
    uint256 public supplyRate;
    uint256 internal _b = 1e27;
    uint256 internal _s = 1e27;
    uint256 internal _at;

    constructor(Usd usd_, uint256 b, uint256 s) {
        usd = usd_;
        receipt = new AToken();
        borrowRate = b;
        supplyRate = s;
        _at = block.timestamp;
    }

    function setRates(uint256 b, uint256 s) external {
        (_b, _s, _at) = (debt(), income(), block.timestamp);
        (borrowRate, supplyRate) = (b, s);
    }

    function income() public view returns (uint256) {
        return _s + _s * supplyRate * (block.timestamp - _at) / (1e18 * 365 days);
    }

    function debt() public view returns (uint256) {
        return _b + _b * borrowRate * (block.timestamp - _at) / (1e18 * 365 days);
    }

    function supply(address, uint256 amount, address onBehalfOf, uint16) external {
        usd.transferFrom(msg.sender, address(this), amount);
        receipt.add(onBehalfOf, amount);
    }

    function withdraw(address, uint256 amount, address to) external returns (uint256) {
        receipt.remove(msg.sender, amount);
        uint256 have = usd.balanceOf(address(this));
        if (have < amount) usd.mint(address(this), amount - have); // interest
        usd.transfer(to, amount);
        return amount;
    }

    function getReserveNormalizedIncome(address) external view returns (uint256) {
        return income();
    }

    function getReserveNormalizedVariableDebt(address) external view returns (uint256) {
        return debt();
    }

    function getReserveData(address) external view returns (ReserveData memory d) {
        d.liquidityIndex = uint128(income());
        d.variableBorrowIndex = uint128(debt());
        d.currentLiquidityRate = uint128(supplyRate * 1e9);
        d.currentVariableBorrowRate = uint128(borrowRate * 1e9);
        d.lastUpdateTimestamp = uint40(block.timestamp);
        d.aTokenAddress = address(receipt);
    }
}

/// Mainnet settings from script/DeployMainnet.s.sol: window 24h, anchor 7 days, deposit cap 250k, ceiling 20%.
contract MeterTimingTest is Test {
    Usd usd;
    Pool pool;
    RateOracle oracle;
    ParityBook book;
    ParityVault vault;
    address lp = makeAddr("lp");
    address alice = makeAddr("alice");
    address keeper = makeAddr("keeper");

    function setUp() public {
        vm.warp(1_798_588_800 + 9 hours); // 09:00 UTC
        usd = new Usd();
        pool = new Pool(usd, 0.063e18, 0.033e18);
        oracle = new RateOracle(pool, 24 hours, 7);
        oracle.poke(address(usd));
        for (uint256 i; i < 9 * 4; ++i) {
            skip(6 hours);
            oracle.poke(address(usd));
        }
        ParityBook.Params memory p = ParityBook.Params({
            width: 0.1e18,
            feeRate: 0.002e18,
            feeShare: 0.5e18,
            vol: 0.08e18,
            ceiling: 0.2e18,
            maxUtil: 0.4e18,
            maxEarn: 0.045e18,
            minBorrow: 0.06e18,
            maxLock: 500_000e6,
            maxDeposit: 250_000e6,
            maxCap: 500_000e6
        });
        book = new ParityBook(
            IERC20Metadata(address(usd)),
            IERC20(address(pool.receipt())),
            oracle,
            250_000e6,
            address(0xA11CE),
            address(0xB0B),
            address(0xFEE),
            IRenderer(address(0)),
            p
        );
        vault = book.vault();
        usd.mint(lp, 250_000e6);
        usd.mint(alice, 1_000_000e6);
        vm.prank(lp);
        usd.approve(address(vault), type(uint256).max);
        vm.prank(alice);
        usd.approve(address(book), type(uint256).max);
        vm.prank(lp);
        vault.deposit(250_000e6, lp, 0);
        for (uint256 i; i < 8 * 4; ++i) {
            skip(6 hours);
            book.roll();
        }
    }

    /// The same LOCK, the same Morpho rates, the same midnights in the oracle. The only difference is whether somebody
    /// made two free calls to `roll`. What the holder is paid must not depend on that.
    function test_payoutDoesNotDependOnWhoCallsRollWhen() public {
        vm.prank(alice);
        (uint256 id, ParityBook.Quote memory q) =
            book.open(ParityBook.Kind.LOCK, 30 days, 500_000e6, 0, 1e18, type(uint256).max, 0, alice);
        console2.log("cost", q.cost, "maxPayout", q.maxPayout);
        uint256 snap = vm.snapshotState();

        uint256 quiet = _run(id, q.maturity, false);
        vm.revertToState(snap);
        uint256 rolled = _run(id, q.maturity, true);

        console2.log("paid when nobody touches the book   ", quiet);
        console2.log("paid when roll() brackets the spike ", rolled);
        console2.log("difference                          ", quiet - rolled);
        assertApproxEqRel(quiet, rolled, 0.001e18, "payout depends on the timing of roll()");
    }

    /// Ten quiet days at 6.3%, two days at 100%, then 6.3% again until maturity. A keeper records every midnight in the
    /// oracle in both runs.
    function _run(uint256 id, uint256 maturity, bool bracket) internal returns (uint256 payout) {
        _days(10);
        if (bracket) book.roll();
        pool.setRates(1e18, 0.5e18);
        _days(2);
        if (bracket) book.roll();
        pool.setRates(0.063e18, 0.033e18);
        while (vm.getBlockTimestamp() < maturity) _days(1);
        payout = book.settle(id);
        assertEq(book.reserved(), 0);
    }

    function _days(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            skip(1 days);
            vm.prank(keeper);
            oracle.poke(address(usd));
        }
    }
}
