// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Eligibility, precomputed net allowance and strict upper edge are trusted policy inputs.
/// Gross and allowance are raw token1 units. The posting code supplies maxNetExclusive
/// as ceil((upperRoot - initialRoot)*liquidity / 2**96).
library Opening {
    function fee(uint128 gross, uint24 prior, uint24 floor, uint128 allowance,
                 uint256 maxNetExclusive) internal pure returns (uint24) {
        if (floor >= prior || prior > 50_000) return prior;
        unchecked {
            uint256 hi = uint256(gross)*(1_000_000-floor)/1_000_000;
            uint256 lo = uint256(gross)*(1_000_000-prior)/1_000_000;
            return hi < maxNetExclusive && hi > lo && hi-lo <= allowance ? floor : prior;
        }
    }
}
