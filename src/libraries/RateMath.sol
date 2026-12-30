// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Pricing maths. Rates are yearly, in WAD (1e18 = 100% a year).
library RateMath {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    /// @dev sqrt(3)/pi: turns a standard deviation into a logistic scale.
    uint256 internal constant LOGISTIC = 0.551328895421792049e18;

    /// @notice Spread of the average rate over `tau` seconds, as a logistic scale.
    /// @dev A driftless rate's time average over tau has variance vol^2 * tau / 3.
    function scale(uint256 vol, uint256 tau) internal pure returns (uint256 s) {
        s = vol * Math.sqrt(tau * WAD / (3 * YEAR)) / 1e9 * LOGISTIC / WAD;
        if (s < 1e12) s = 1e12;
    }

    /// @notice Expected value of max(average - strike, 0) for a logistic average centred on `f`.
    /// @dev s * ln(1 + e^x), with x = (f - k) / s. Never below intrinsic value or zero.
    function callRate(int256 f, int256 k, uint256 s) internal pure returns (uint256) {
        int256 d = f - k;
        int256 x = d * 1e18 / int256(s);
        if (x >= 40e18) return uint256(d);
        if (x <= -40e18) return 0;
        uint256 v = s * softplus(x) / WAD;
        return d > 0 && v < uint256(d) ? uint256(d) : v;
    }

    /// @notice ln(1 + e^x) for |x| < 40, in WAD.
    function softplus(int256 x) internal pure returns (uint256) {
        // ln(1+e^x) = max(x,0) + ln(1+e^-|x|)
        uint256 a = uint256(x < 0 ? -x : x);
        uint256 tail = ln1p(expNeg(a));
        return x > 0 ? a + tail : tail;
    }

    /// @notice e^-a for a in [0, 40e18].
    function expNeg(uint256 a) internal pure returns (uint256) {
        // halve until < 2^-6 territory, use a Taylor series on 1e27, then square back up
        uint256 y = a * 1e9 / 4096;
        uint256 one = 1e27;
        uint256 e = one + y + y * y / one / 2 + y * y / one * y / one / 6 + y * y / one * y / one * y / one / 24;
        for (uint256 i; i < 12; ++i) {
            e = e * e / one;
        }
        return 1e45 / e;
    }

    /// @notice ln(1 + z) for z in [0, 1e18], through the atanh series.
    function ln1p(uint256 z) internal pure returns (uint256) {
        uint256 t = z * 1e27 / (2e18 + z); // in 1e27
        uint256 t2 = t * t / 1e27;
        uint256 term = t;
        uint256 sum = t;
        for (uint256 i = 3; i <= 27; i += 2) {
            term = term * t2 / 1e27;
            sum += term / i;
        }
        return 2 * sum / 1e9;
    }
}
