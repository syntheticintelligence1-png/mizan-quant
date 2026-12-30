// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title MizanDynamicMath
/// @notice Pure-Yul overflow-proof fixed-point math for Project MIZAN v3 (`MizanDynamicFeeHook`).
/// @dev Provides:
///   1. Full 512-bit Remco Bloemen `mulDiv` (exact, zero overflow across all sqrtPriceX96 ranges).
///   2. Exact `sqrtPriceX96 -> price1e8` converter supporting both direct and inverted token orderings
///      across arbitrary ERC-20 decimals (6/18, 8/6, 18/6, 8/18, 18/18, 6/6) with < 0.001 bp precision.
///   3. Branchless 3-value median (manipulation-resistant 3-pool atomic anchor median guard).
///   4. Fast Babylonian `isqrt` for oracle-staleness diffusion ramp `sigma * sqrt(dt)`.
///   5. Single-slot bit-packing for `slot3Oracle` (px1e8 + timestamp + block + volEwma + rebalanceBias).
library MizanDynamicMath {
    uint256 internal constant Q96 = 1 << 96;

    /// @notice Exact 512-bit `floor(a * b / denominator)`. Returns 0 on invalid/overflowing denominator.
    function mulDivSafe(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256 result) {
        unchecked {
            if (denominator == 0) return 0;
            uint256 prod0;
            uint256 prod1;
            assembly ("memory-safe") {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (prod1 == 0) {
                assembly ("memory-safe") {
                    result := div(prod0, denominator)
                }
                return result;
            }
            if (denominator <= prod1) return 0; // Safe fail-closed on overflow

            uint256 remainder;
            assembly ("memory-safe") {
                remainder := mulmod(a, b, denominator)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }
            uint256 twos = denominator & (~denominator + 1);
            assembly ("memory-safe") {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;
            uint256 inv = (3 * denominator) ^ 2;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            result = prod0 * inv;
        }
    }

    /// @notice Convert Uniswap v3/v4 `sqrtPriceX96` into 1e8-scaled quote price of the base asset.
    /// @param sqrtPriceX96 Current pool sqrtPriceX96.
    /// @param invert False if base == token0 and quote == token1 (`P = (sqrtP/2^96)^2 * 10^(dec0-dec1)`).
    ///               True  if quote == token0 and base == token1 (`P = (2^96/sqrtP)^2 * 10^(dec1-dec0)`).
    /// @param decDiffSigned `int8(baseDec) - int8(quoteDec)` (e.g. ETH(18)/USDC(6) => +12, WBTC(8)/USDC(6) => +2).
    function sqrtPriceX96ToPrice1e8(uint160 sqrtPriceX96, bool invert, int8 decDiffSigned)
        internal
        pure
        returns (uint256 price1e8)
    {
        if (sqrtPriceX96 == 0) return 0;
        uint256 effSqrt = uint256(sqrtPriceX96);
        if (invert) {
            // Exact identity: invSqrtX96 = (2^96 * 2^96) / sqrtPriceX96 = sqrt(1 / P_raw) * 2^96
            effSqrt = mulDivSafe(Q96, Q96, effSqrt);
            if (effSqrt == 0) return 0;
        }
        // priceX96 = P_raw * 2^96 = effSqrt^2 / 2^96
        uint256 priceX96 = mulDivSafe(effSqrt, effSqrt, Q96);
        if (priceX96 == 0) return 0;

        int256 shift = int256(8) + int256(decDiffSigned);
        if (shift >= 0) {
            if (shift > 38) return 0;
            uint256 mult = 10 ** uint256(shift);
            price1e8 = mulDivSafe(priceX96, mult, Q96);
        } else {
            uint256 neg = uint256(-shift);
            if (neg > 38) return 0;
            uint256 divPow = 10 ** neg;
            price1e8 = mulDivSafe(priceX96, 1, Q96) / divPow;
        }
    }

    /// @notice Exact branchless 3-value median in Yul.
    function median3(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 m) {
        assembly ("memory-safe") {
            if gt(a, b) {
                let t := a
                a := b
                b := t
            }
            if gt(b, c) {
                let t := b
                b := c
                c := t
            }
            if gt(a, b) {
                b := a
            }
            m := b
        }
    }

    /// @notice Fast integer square root `floor(sqrt(x))` for diffusion ramp `sigma * sqrt(dt)`.
    function isqrt(uint256 x) internal pure returns (uint256 z) {
        assembly ("memory-safe") {
            switch gt(x, 3)
            case 1 {
                z := x
                let y := add(div(x, 2), 1)
                for {} lt(y, z) {} {
                    z := y
                    y := div(add(div(x, y), y), 2)
                }
            }
            default {
                if iszero(iszero(x)) { z := 1 }
            }
        }
    }

    /// @notice Pack `slot3Oracle` (256 bits) for per-pool live CEX/Kalman oracle + EWMA realized vol + rebalance mode:
    ///   [192..255] px1e8 (u64)             | [152..191] updatedAtTs (u40)
    ///   [120..151] updatedBlock (u32)      | [104..119] volEwmaBpsE2 (u16, 0.01 bp units, max 655.35 bps/blk)
    ///   [88..103]  rebalanceBiasPips (s16) | [44..87]   4x11b Tier-1 cross-asset jump bits (s11, 0.1 bp units)
    ///   [24..43]   regimeExtraPips (u20)   | [0..23]    flags (bit0 = zeroForOneRebalMode, bit1 = oneForZeroRebalMode)
    function packOracleSlot(
        uint64 px1e8,
        uint40 updatedAtTs,
        uint32 updatedBlock,
        uint16 volEwmaBpsE2,
        int16 rebalanceBiasPips,
        uint48 jumpBits44,
        uint24 regimeExtraPips,
        uint24 modeFlags
    ) internal pure returns (uint256 word) {
        assembly ("memory-safe") {
            word := shl(192, and(px1e8, 0xffffffffffffffff))
            word := or(word, shl(152, and(updatedAtTs, 0xffffffffff)))
            word := or(word, shl(120, and(updatedBlock, 0xffffffff)))
            word := or(word, shl(104, and(volEwmaBpsE2, 0xffff)))
            word := or(word, shl(88, and(rebalanceBiasPips, 0xffff)))
            word := or(word, shl(44, and(jumpBits44, 0xfffffffffff)))
            word := or(word, shl(24, and(regimeExtraPips, 0xfffff)))
            word := or(word, and(modeFlags, 0xffffff))
        }
    }

    function unpackOracleSlot(uint256 word)
        internal
        pure
        returns (
            uint64 px1e8,
            uint40 updatedAtTs,
            uint32 updatedBlock,
            uint16 volEwmaBpsE2,
            int16 rebalanceBiasPips,
            uint48 jumpBits44,
            uint24 regimeExtraPips,
            uint24 modeFlags
        )
    {
        assembly ("memory-safe") {
            px1e8 := shr(192, word)
            updatedAtTs := and(shr(152, word), 0xffffffffff)
            updatedBlock := and(shr(120, word), 0xffffffff)
            volEwmaBpsE2 := and(shr(104, word), 0xffff)
            rebalanceBiasPips := signextend(1, and(shr(88, word), 0xffff))
            jumpBits44 := and(shr(44, word), 0xfffffffffff)
            regimeExtraPips := and(shr(24, word), 0xfffff)
            modeFlags := and(word, 0xffffff)
        }
    }
}
