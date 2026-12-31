// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IV3AnchorMinimal {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// @title MizanAlphaMath
/// @notice Pure-spot geometric benchmark, inventory-skew crystallization gate, multi-decimal valuation,
///         and flash-resistant 36s-TWAP V3/AeroCL/PCSv3 anchor math for `MizanAlphaVaultV2`.
library MizanAlphaMath {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant Q96 = 1 << 96;
    uint16 internal constant MAX_CRYSTALLIZE_SKEW_BPS = 1_500; // [35/65 .. 65/35]

    error InventorySkewExceedsCrystallizeGate(uint256 skewBps, uint16 maxSkewBps);

    /// @notice Exact integer floor square root (Babylonian Newton-Raphson).
    function sqrt(uint256 y) internal pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }

    /// @notice Path-independent geometric AMM benchmark `WAD * sqrt(P_t / P_0)` (+0.000000% HODL ratchet).
    function geometricBenchmarkIndex(uint256 initPx1e8, uint256 curPx1e8)
        internal
        pure
        returns (uint256 indexE18)
    {
        if (initPx1e8 == 0 || curPx1e8 == 0) return WAD;
        uint256 ratioE36 = mulDivSafe(curPx1e8, 1e36, initPx1e8);
        indexE18 = ratioE36 == 0 ? WAD : sqrt(ratioE36);
    }

    /// @notice Absolute portfolio skew from 50/50 in bps (0 = 50/50, 5000 = 100/0).
    function computeInventorySkewBps(uint256 baseValQuote, uint256 quoteValQuote)
        internal
        pure
        returns (uint256 skewBps)
    {
        uint256 total = baseValQuote + quoteValQuote;
        if (total == 0) return 0;
        uint256 baseWeightBps = mulDivSafe(baseValQuote, 10_000, total);
        skewBps = baseWeightBps >= 5_000 ? (baseWeightBps - 5_000) : (5_000 - baseWeightBps);
    }

    /// @notice Computes Alpha-HWM fee shares strictly above `sqrt(P_t / P_0)` HWM,
    ///         reverting `InventorySkewExceedsCrystallizeGate` whenever `skewBps > 1500`.
    function computeAlphaHwmFeeShares(
        uint256 baseValQuote,
        uint256 quoteValQuote,
        uint256 totalSupply,
        uint256 virtualShares,
        uint256 virtualAssets,
        uint256 initPx1e8,
        uint256 curPx1e8,
        uint256 hwmAlphaE18,
        uint16 perfFeeBps
    ) internal pure returns (uint256 feeShares, uint256 newHwmAlphaE18) {
        uint256 navQuote = baseValQuote + quoteValQuote;
        if (totalSupply == 0 || navQuote == 0 || initPx1e8 == 0 || curPx1e8 == 0 || perfFeeBps == 0) {
            return (0, hwmAlphaE18);
        }

        uint256 skewBps = computeInventorySkewBps(baseValQuote, quoteValQuote);
        if (skewBps > MAX_CRYSTALLIZE_SKEW_BPS) {
            revert InventorySkewExceedsCrystallizeGate(skewBps, MAX_CRYSTALLIZE_SKEW_BPS);
        }

        uint256 indexE18 = geometricBenchmarkIndex(initPx1e8, curPx1e8);
        uint256 navPerShareE18 = mulDivSafe(navQuote + virtualAssets, WAD, totalSupply + virtualShares);
        uint256 curAlphaE18 = mulDivSafe(navPerShareE18, WAD, indexE18);
        if (curAlphaE18 <= hwmAlphaE18) {
            return (0, hwmAlphaE18);
        }

        uint256 excessAlphaE18 = curAlphaE18 - hwmAlphaE18;
        uint256 excessNavPerShareE18 = mulDivSafe(excessAlphaE18, indexE18, WAD);
        uint256 totalAlphaGainQuote = mulDivSafe(excessNavPerShareE18, totalSupply, WAD);
        uint256 feeAssetsQuote = mulDivSafe(totalAlphaGainQuote, uint256(perfFeeBps), 10_000);
        if (feeAssetsQuote == 0 || feeAssetsQuote >= navQuote) {
            return (0, curAlphaE18);
        }

        feeShares = mulDivSafe(feeAssetsQuote, totalSupply + virtualShares, navQuote - feeAssetsQuote);
        if (feeShares == 0) {
            return (0, curAlphaE18);
        }
        uint256 postNavPerShareE18 = mulDivSafe(navQuote + virtualAssets, WAD, totalSupply + feeShares + virtualShares);
        newHwmAlphaE18 = mulDivSafe(postNavPerShareE18, WAD, indexE18);
        if (newHwmAlphaE18 < hwmAlphaE18) newHwmAlphaE18 = hwmAlphaE18;
    }

    /// @notice Multi-decimal pure-spot valuation supporting arbitrary `(baseDec, quoteDec)` pairs (6, 8, 18).
    function valueBaseInQuoteUnits(uint256 baseRaw, uint256 pxQuotePerBase1e8, uint8 baseDec, uint8 quoteDec)
        internal
        pure
        returns (uint256 quoteRaw)
    {
        if (baseRaw == 0 || pxQuotePerBase1e8 == 0) return 0;
        if (quoteDec >= baseDec) {
            uint256 scaleUp = 10 ** uint256(quoteDec - baseDec);
            if (pxQuotePerBase1e8 <= type(uint256).max / scaleUp) {
                quoteRaw = mulDivSafe(baseRaw, pxQuotePerBase1e8 * scaleUp, 1e8);
            } else {
                quoteRaw = mulDivSafe(baseRaw, pxQuotePerBase1e8, 1e8) * scaleUp;
            }
        } else {
            uint256 scaleDown = (10 ** uint256(baseDec - quoteDec)) * 1e8;
            quoteRaw = mulDivSafe(baseRaw, pxQuotePerBase1e8, scaleDown);
        }
    }

    /// @notice Resolves whether `v3Anchor` needs inversion so price is always `quote(asset) / base`.
    function resolveV3Invert(address v3Anchor, address asset, bool fallbackInvert) internal view returns (bool) {
        (bool ok0, bytes memory r0) = v3Anchor.staticcall(abi.encodeWithSelector(0x0dfe1681)); // token0()
        (bool ok1, bytes memory r1) = v3Anchor.staticcall(abi.encodeWithSelector(0xd21220a7)); // token1()
        if (ok0 && ok1 && r0.length >= 32 && r1.length >= 32) {
            address t0 = abi.decode(r0, (address));
            address t1 = abi.decode(r1, (address));
            if (t0 == asset && t1 != asset) return true;
            if (t1 == asset && t0 != asset) return false;
        }
        return fallbackInvert;
    }

    /// @notice Flash-resistant 36s-TWAP price in 1e8 quote-per-base units (`observe([36,0])` with `slot0()` fallback).
    ///         Uses low-level `staticcall` for `slot0()` to support both AeroCL 6-word and UniV3/PCSv3 7-word layouts.
    function readV3AnchorPrice1e8(address v3Anchor, bool invert, uint8 baseDec, uint8 quoteDec)
        internal
        view
        returns (uint256 px1e8)
    {
        if (v3Anchor == address(0)) return 0;
        uint160 twapSp = readV3TwapSqrtP(v3Anchor, invert, 36);
        uint160 spotSp = readV3SpotSqrtP(v3Anchor, invert);
        uint160 effSp = twapSp > 0 ? twapSp : spotSp;
        if (effSp == 0) return 0;
        int8 decDiff = int8(int256(uint256(baseDec)) - int256(uint256(quoteDec)));
        px1e8 = sqrtPriceX96ToPrice1e8(effSp, false, decDiff);
    }

    function readV3SpotSqrtP(address v3Anchor, bool invert) internal view returns (uint160) {
        (bool ok, bytes memory raw) = v3Anchor.staticcall(abi.encodeWithSelector(0x3850c7bd)); // slot0()
        if (!ok || raw.length < 32) return 0;
        uint160 sp;
        assembly ("memory-safe") {
            sp := mload(add(raw, 32))
        }
        if (sp == 0) return 0;
        if (!invert) return sp;
        uint256 inv = (uint256(1) << 192) / uint256(sp);
        return inv > type(uint160).max ? 0 : uint160(inv);
    }

    function readV3TwapSqrtP(address v3Anchor, bool invert, uint32 secAgo) internal view returns (uint160) {
        uint32[] memory agos = new uint32[](2);
        agos[0] = secAgo;
        agos[1] = 0;
        try IV3AnchorMinimal(v3Anchor).observe(agos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            if (tickCumulatives.length < 2) return 0;
            int56 delta = tickCumulatives[1] - tickCumulatives[0];
            int56 dur = int56(uint56(secAgo));
            int24 twapTick = int24(delta / dur);
            if (delta < 0 && (delta % dur) != 0) twapTick -= 1;
            int24 adjTick = invert ? -twapTick : twapTick;
            return getSqrtRatioAtTick(adjTick);
        } catch {
            return 0;
        }
    }

    function sqrtPriceX96ToPrice1e8(uint160 sqrtPriceX96, bool invert, int8 decDiffSigned)
        internal
        pure
        returns (uint256 price1e8)
    {
        if (sqrtPriceX96 == 0) return 0;
        uint256 effSqrt = uint256(sqrtPriceX96);
        if (invert) {
            effSqrt = mulDivSafe(Q96, Q96, effSqrt);
            if (effSqrt == 0) return 0;
        }
        uint256 priceX96 = mulDivSafe(effSqrt, effSqrt, Q96);
        if (priceX96 == 0) return 0;

        int256 shift = int256(8) + int256(decDiffSigned);
        if (shift >= 0) {
            if (shift > 38) return 0;
            price1e8 = mulDivSafe(priceX96, 10 ** uint256(shift), Q96);
        } else {
            uint256 neg = uint256(-shift);
            if (neg > 38) return 0;
            price1e8 = mulDivSafe(priceX96, 1, Q96) / (10 ** neg);
        }
    }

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
            if (denominator <= prod1) return 0;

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

    function getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            uint256 ratio =
                (absTick & 0x1) != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
            if ((absTick & 0x2) != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if ((absTick & 0x4) != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if ((absTick & 0x8) != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if ((absTick & 0x10) != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if ((absTick & 0x20) != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if ((absTick & 0x40) != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if ((absTick & 0x80) != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if ((absTick & 0x100) != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if ((absTick & 0x200) != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if ((absTick & 0x400) != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if ((absTick & 0x800) != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if ((absTick & 0x1000) != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if ((absTick & 0x2000) != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if ((absTick & 0x4000) != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if ((absTick & 0x8000) != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if ((absTick & 0x10000) != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if ((absTick & 0x20000) != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if ((absTick & 0x40000) != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if ((absTick & 0x80000) != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
            if (tick > 0) ratio = type(uint256).max / ratio;
            sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }
}
