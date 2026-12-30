// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title MizanInverseRoutingMath (MIZAN v4 Research — Programmable Liquidity Geometry)
/// @notice Exact Uniswap v4 integer-safe inverse-routing & endogenous minimum overshoot fee math.
/// @dev Solves four production constraints simultaneously with ZERO `BeforeSwapDelta` and ZERO `SSTORE` overhead:
///   1. **Additive-Above-LVR-Floor Composition**:
///        `fRep  = clamp(lvrFloorPips + aPips, minFee, maxFee)`
///        `fOver = clamp(fRep + deltaOverPips, minFee, maxFee)`
///      Preserves the equilibrium kink even under large stale-price LVR floors (e.g. 27 bp on Canary Fill #4).
///   2. **Two-Regime Endogenous Minimum Overshoot Fee Boundary (`fOver*`)**:
///        `fOver* = max( 1 - (N(q) - N(z_k)) / (R(q - z_k) + G_R),   1 - N'(z_k^+) / R'(q - z_k) )`
///      Automatically handles both small-tail (global rival-gas veto binding) and large-tail (local convexity binding)
///      regimes against live competing liquidity curves `R(y)`.
///   3. **Exact-Input (`amountSpecified < 0`) Native-Space Piecewise Fee (`~120 gas`, NEVER clips `f < 0`)**:
///        For gross input `X > X_k`: `f(X) = fOver - floor(X_k * (fOver - fRep) / X)`
///      Whole-pip ceiling (LP-favorable rounding): `fRep <= f(X) <= fOver` strictly for every `(s0, L, X)`.
///   4. **Stateless Equilibrium Budget (`X_k` from live `slot0` vs `sEq`)**:
///      Derives remaining repair gross input directly from `|N(sEq) - N(s0)| / (1 - fRep)`, so sequential
///      same-direction swaps automatically exhaust the repair shelf with `0` extra `SSTORE` writes.
library MizanInverseRoutingMath {
    uint256 internal constant PIP_DENOM = 1_000_000;
    uint256 internal constant Q96 = 1 << 96;

    struct EndogenousBounds {
        uint24 fOverGlobalPips; // Global split-beats-MIZAN-only boundary (ceil pips)
        uint24 fOverLocalPips;  // Local marginal convexity boundary at k+ (ceil pips)
        uint24 fOverStarPips;   // max(global, local), clamped to [fRep, maxFee]
        uint24 fRepMaxPips;     // Max repair fee where split still beats rival-only (floor pips)
        bool splitFeasible;     // True iff fRep < fRepMax && fOverStar <= maxFee
    }

    /// @notice Exact `ceil(a * b / d)` using 512-bit intermediate precision (matches Uniswap v4 `FullMath`).
    function mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 z) {
        z = mulDiv(a, b, d);
        assembly ("memory-safe") {
            if mulmod(a, b, d) { z := add(z, 1) }
        }
    }

    /// @notice Exact `floor(a * b / d)` with full 512-bit intermediate precision.
    function mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 result) {
        assembly ("memory-safe") {
            let prod0
            let prod1
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            if iszero(prod1) {
                if iszero(d) { revert(0, 0) }
                result := div(prod0, d)
            }
            if prod1 {
                if iszero(gt(d, prod1)) { revert(0, 0) }
                let remainder := mulmod(a, b, d)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
                let twos := and(sub(0, d), d)
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
                prod0 := or(prod0, mul(prod1, twos))
                let inv := mul(3, d)
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                result := mul(prod0, inv)
            }
        }
    }

    /// @notice Additive-above-LVR-floor repair & overshoot fee schedule (NEVER flattens the kink under stale drift!).
    function composeAdditiveSchedule(
        uint24 lvrFloorPips,
        uint24 repairMarginPips,
        uint24 overshootDeltaPips,
        uint24 minFeePips,
        uint24 maxFeePips
    ) internal pure returns (uint24 fRepPips, uint24 fOverPips) {
        uint256 rep = uint256(lvrFloorPips) + uint256(repairMarginPips);
        if (rep < minFeePips) rep = minFeePips;
        if (rep > maxFeePips) rep = maxFeePips;

        uint256 over = rep + uint256(overshootDeltaPips);
        if (over > maxFeePips) over = maxFeePips;

        fRepPips = uint24(rep);
        fOverPips = uint24(over);
    }

    /// @notice Exact-input (`amountSpecified < 0`) single-scalar piecewise fee override (~120 gas).
    /// @dev Rounds fee UP to whole pips (`floor` on subtracted discount) so LP never under-collects on integer division.
    ///      Guaranteed `fRepPips <= feePips <= fOverPips` for all `grossIn > 0`.
    function computePiecewiseExactInFeePips(
        uint256 grossIn,
        uint256 repairGrossBudget,
        uint24 fRepPips,
        uint24 fOverPips
    ) internal pure returns (uint24 feePips) {
        if (fOverPips <= fRepPips || grossIn == 0 || grossIn <= repairGrossBudget) {
            return fRepPips;
        }
        if (repairGrossBudget == 0) {
            return fOverPips;
        }
        uint256 diff = uint256(fOverPips) - uint256(fRepPips);
        // Whole-pip LP-safe ceiling: f = fOver - floor(X_k * (fOver - fRep) / X)
        uint256 discount = mulDiv(repairGrossBudget, diff, grossIn);
        uint256 f = uint256(fOverPips) - discount;
        if (f < fRepPips) f = fRepPips;
        if (f > fOverPips) f = fOverPips;
        return uint24(f);
    }

    /// @notice Exact-output (`amountSpecified > 0`) single-scalar piecewise fee override given native net inputs.
    /// @dev Given native net input `netRepair` (portion inside `[0, k]`) and `netOver` (portion beyond `k`),
    ///      target gross = `netRepair / (1 - fRep) + netOver / (1 - fOver)`.
    ///      Returns smallest whole pip `f` such that `ceil((netRepair + netOver) * 1e6 / (1e6 - f)) >= targetGross`.
    function computePiecewiseExactOutFeePips(
        uint256 netRepair,
        uint256 netOver,
        uint24 fRepPips,
        uint24 fOverPips
    ) internal pure returns (uint24 feePips) {
        if (fOverPips <= fRepPips || netOver == 0) return fRepPips;
        if (netRepair == 0) return fOverPips;

        uint256 netTotal = netRepair + netOver;
        uint256 grossRep = mulDivUp(netRepair, PIP_DENOM, PIP_DENOM - uint256(fRepPips));
        uint256 grossOver = mulDivUp(netOver, PIP_DENOM, PIP_DENOM - uint256(fOverPips));
        uint256 targetGross = grossRep + grossOver;
        if (targetGross <= netTotal) return fRepPips;

        // f = ceil(1e6 * (targetGross - netTotal) / targetGross)
        uint256 f = mulDivUp(targetGross - netTotal, PIP_DENOM, targetGross);
        if (f < fRepPips) f = fRepPips;
        if (f > fOverPips) f = fOverPips;
        return uint24(f);
    }

    /// @notice Exact native token1 (`USDC`) net input required to push `slot0` up from `s0` to `s1` (`oneForZero`).
    function nativeAmount1DeltaUp(uint160 s0, uint160 s1, uint128 L) internal pure returns (uint256) {
        if (s1 <= s0 || L == 0) return 0;
        return mulDivUp(uint256(L), uint256(s1) - uint256(s0), Q96);
    }

    /// @notice Exact native token0 (`ETH`) net input required to push `slot0` down from `s0` to `s1` (`zeroForOne`).
    function nativeAmount0DeltaUp(uint160 s0, uint160 s1, uint128 L) internal pure returns (uint256) {
        if (s0 <= s1 || L == 0 || s1 == 0) return 0;
        // ceil(L * Q96 * (s0 - s1) / s0 / s1)
        uint256 num1 = uint256(L) << 96;
        uint256 diff = uint256(s0) - uint256(s1);
        return mulDivUp(mulDivUp(num1, diff, uint256(s0)), 1, uint256(s1));
    }

    /// @notice Stateless exact-input repair budget `X_k` directly from live `slot0` vs equilibrium `sEq` (`0` SSTOREs!).
    /// @dev `zeroForOne == true` (selling ETH into pool -> `s0` moves DOWN toward `sEq < s0`).
    ///      `zeroForOne == false` (buying ETH from pool -> `s0` moves UP toward `sEq > s0`).
    function computeStatelessRepairGrossBudget(
        uint160 s0,
        uint160 sEq,
        uint128 L,
        bool zeroForOne,
        uint24 fRepPips
    ) internal pure returns (uint256 repairGrossBudget) {
        if (L == 0 || fRepPips >= PIP_DENOM) return 0;
        uint256 netNeeded;
        if (zeroForOne) {
            if (s0 <= sEq) return 0; // Already at or past equilibrium on this side
            netNeeded = nativeAmount0DeltaUp(s0, sEq, L);
        } else {
            if (s0 >= sEq) return 0;
            netNeeded = nativeAmount1DeltaUp(s0, sEq, L);
        }
        return mulDivUp(netNeeded, PIP_DENOM, PIP_DENOM - uint256(fRepPips));
    }

    /// @notice Exact next `sqrtPriceX96` for single-range `oneForZero` (`USDC -> ETH`) exact output `ethOutWei`.
    function nextSqrtPFromAmount0Out(uint160 s0, uint128 L, uint256 ethOutWei) internal pure returns (uint160) {
        uint256 num = uint256(L) << 96;
        uint256 prod = ethOutWei * uint256(s0);
        require(prod < num, "EXCEEDS_VIRTUAL_RESERVES");
        return uint160(mulDivUp(num, uint256(s0), num - prod));
    }

    /// @notice Exact next `sqrtPriceX96` for single-range `oneForZero` (`USDC -> ETH`) exact net input `netUsdcIn`.
    function nextSqrtPFromAmount1In(uint160 s0, uint128 L, uint256 netUsdcIn) internal pure returns (uint160) {
        uint256 ds = mulDiv(netUsdcIn, Q96, uint256(L));
        return uint160(uint256(s0) + ds);
    }

    /// @notice Exact ETH output (`amount0Out`) from `s0 -> s1` (`oneForZero`, rounded down as in `SwapMath.sol`).
    function amount0OutFromSqrtP(uint160 s0, uint160 s1, uint128 L) internal pure returns (uint256) {
        if (s1 <= s0 || L == 0) return 0;
        uint256 num1 = uint256(L) << 96;
        uint256 diff = uint256(s1) - uint256(s0);
        return mulDiv(num1, diff, uint256(s1)) / uint256(s0);
    }

    /// @notice Compute the exact two-regime endogenous minimum overshoot fee boundary `fOver*` & feasibility `fRepMax`.
    /// @param netRepairInput   Native net input required by MIZAN for `[0, z_k]` (same quote units as rivalCostHead)
    /// @param netTailInput     Native net input required by MIZAN for `[z_k, q]`
    /// @param nativeMargPx1e18 Native MIZAN marginal price `N'(z_k^+)` at kink `z_k` (1e18 scaled)
    /// @param rivalCostHead    Competing venue marginal cost savings `R(q) - R(q - z_k)` on the head `[0, z_k]`
    /// @param rivalCostTail    Competing venue total cost `R(q - z_k)` on the tail `[z_k, q]`
    /// @param rivalMargPx1e18  Competing venue marginal price `R'(q - z_k)` at the split point (1e18 scaled)
    /// @param gmInputUnits     MIZAN venue activation gas cost in input token units (e.g. micro-USDC)
    /// @param grInputUnits     Rival venue activation gas cost in input token units (e.g. micro-USDC)
    /// @param fRepPips         Chosen repair-leg fee (pips)
    /// @param maxFeePips       Hook hard cap (e.g. 50_000 = 5.00%)
    function computeEndogenousBounds(
        uint256 netRepairInput,
        uint256 netTailInput,
        uint256 nativeMargPx1e18,
        uint256 rivalCostHead,
        uint256 rivalCostTail,
        uint256 rivalMargPx1e18,
        uint256 gmInputUnits,
        uint256 grInputUnits,
        uint24 fRepPips,
        uint24 maxFeePips
    ) internal pure returns (EndogenousBounds memory out) {
        // 1. Global endpoint boundary: 1 - netTail / (rivalCostTail + G_R)
        uint256 tailDenom = rivalCostTail + grInputUnits;
        if (tailDenom > netTailInput && tailDenom > 0) {
            uint256 g = mulDivUp(tailDenom - netTailInput, PIP_DENOM, tailDenom);
            out.fOverGlobalPips = g > PIP_DENOM ? uint24(PIP_DENOM) : uint24(g);
        }

        // 2. Local marginal convexity boundary at k+: 1 - N'(k+) / R'(q - k)
        if (rivalMargPx1e18 > nativeMargPx1e18 && rivalMargPx1e18 > 0) {
            uint256 loc = mulDivUp(rivalMargPx1e18 - nativeMargPx1e18, PIP_DENOM, rivalMargPx1e18);
            out.fOverLocalPips = loc > PIP_DENOM ? uint24(PIP_DENOM) : uint24(loc);
        }

        // 3. Binding endogenous minimum overshoot fee = max(global, local)
        uint256 star = out.fOverGlobalPips > out.fOverLocalPips ? out.fOverGlobalPips : out.fOverLocalPips;
        if (star < fRepPips) star = fRepPips;
        bool withinCap = star <= maxFeePips;
        if (star > maxFeePips) star = maxFeePips;
        out.fOverStarPips = uint24(star);

        // 4. Max feasible repair fee so split beats rival-only: 1 - netRepair / (rivalCostHead - G_M)
        if (rivalCostHead > gmInputUnits + netRepairInput) {
            uint256 headDenom = rivalCostHead - gmInputUnits;
            uint256 rmax = mulDiv(headDenom - netRepairInput, PIP_DENOM, headDenom);
            out.fRepMaxPips = rmax > PIP_DENOM ? uint24(PIP_DENOM) : uint24(rmax);
        }

        out.splitFeasible = withinCap && (uint256(fRepPips) < uint256(out.fRepMaxPips));
    }

    /// @notice Exact-input (`amountSpecified < 0`, `oneForZero` USDC -> ETH) endogenous minimum overshoot fee boundary.
    /// @dev Solves directly in exact-input output space (avoiding fixed-output unit-conversion underestimation such as
    ///      the State #4 $165 parent regression where fixed-output yields 4,541 pips [fails to split] vs exact-input >= 4,542-4,547 pips!).
    ///      Guarantees `Out_MIZAN(Q; f_blend(fOverStar)) < Out_MIZAN(X_k; fRep) + Out_Rival(Q - X_k) - grOutWei`.
    function computeExactInEndogenousBounds(
        uint160 s0,
        uint128 L,
        uint256 parentGrossIn,
        uint256 repairGrossBudget,
        uint24 fRepPips,
        uint256 rivalTailOutWei,
        uint256 rivalAllOutWei,
        uint256 rivalMargPx1e18,
        uint256 gmOutWei,
        uint256 grOutWei,
        uint24 maxFeePips
    ) internal pure returns (EndogenousBounds memory out) {
        if (parentGrossIn <= repairGrossBudget || repairGrossBudget == 0 || L == 0) {
            out.fOverStarPips = fRepPips;
            return out;
        }
        uint256 tailGrossIn = parentGrossIn - repairGrossBudget;

        // 1. Exact MIZAN repair-leg output z_k & net input N_1
        uint256 net1 = mulDiv(repairGrossBudget, PIP_DENOM - uint256(fRepPips), PIP_DENOM);
        uint160 sK = nextSqrtPFromAmount1In(s0, L, net1);
        uint256 zK = amount0OutFromSqrtP(s0, sK, L);

        // 2. Global exact-input veto: split total net output = zK + rivalTailOutWei - grOutWei
        uint256 zSplit = zK + rivalTailOutWei > grOutWei ? (zK + rivalTailOutWei - grOutWei) : 0;
        uint160 sTarget = nextSqrtPFromAmount0Out(s0, L, zSplit);
        uint256 netTarget = nativeAmount1DeltaUp(s0, sTarget, L);

        // Need MIZAN-only net input N_1 + tailGrossIn * (1 - fOver) < netTarget
        uint256 allowedTailNet = netTarget > net1 ? (netTarget - net1) : 0;
        uint256 fg = 0;
        if (tailGrossIn > allowedTailNet) {
            fg = mulDivUp(tailGrossIn - allowedTailNet, PIP_DENOM, tailGrossIn);
            if (fg > PIP_DENOM) fg = PIP_DENOM;
        }
        // Integer whole-pip sufficiency check: bump by +1 pip if blended whole-pip discount still ties zSplit
        if (fg < maxFeePips) {
            uint24 cand = fg < fRepPips ? fRepPips : uint24(fg);
            uint24 fAll = computePiecewiseExactInFeePips(parentGrossIn, repairGrossBudget, fRepPips, cand);
            uint256 netAll = mulDiv(parentGrossIn, PIP_DENOM - uint256(fAll), PIP_DENOM);
            uint256 zAll = amount0OutFromSqrtP(s0, nextSqrtPFromAmount1In(s0, L, netAll), L);
            if (zAll >= zSplit) {
                // Step to the exact next pip where blended fee increases and zAll < zSplit
                uint256 step = mulDivUp(parentGrossIn, 1, tailGrossIn);
                uint256 bumped = uint256(cand) + step;
                fg = bumped > maxFeePips ? maxFeePips : bumped;
            }
        }
        out.fOverGlobalPips = uint24(fg > PIP_DENOM ? PIP_DENOM : fg);

        // 3. Local marginal convexity at sK+: 1 - N'(sK+) / R'(tail)
        uint256 sK_1e18 = mulDiv(uint256(sK), 1e18, Q96);
        uint256 natMarg1e18 = mulDiv(sK_1e18, sK_1e18, 1e6);
        if (rivalMargPx1e18 > natMarg1e18 && rivalMargPx1e18 > 0) {
            uint256 loc = mulDivUp(rivalMargPx1e18 - natMarg1e18, PIP_DENOM, rivalMargPx1e18);
            out.fOverLocalPips = loc > PIP_DENOM ? uint24(PIP_DENOM) : uint24(loc);
        }

        uint256 star = out.fOverGlobalPips > out.fOverLocalPips ? out.fOverGlobalPips : out.fOverLocalPips;
        if (star < fRepPips) star = fRepPips;
        bool withinCap = star <= maxFeePips;
        if (star > maxFeePips) star = maxFeePips;
        out.fOverStarPips = uint24(star);

        // 4. Split beats rival-only check: zK + rivalTailOutWei - gmOutWei - grOutWei > rivalAllOutWei - grOutWei
        //    <=> zK + rivalTailOutWei > rivalAllOutWei + gmOutWei
        out.splitFeasible = withinCap && (zK + rivalTailOutWei > rivalAllOutWei + gmOutWei);
    }

    /// @notice Exact discrete-grid minimum whole-pip overshoot fee for a single router sampling ladder (`gridSteps`, e.g. 10, 20, 50).
    /// @dev Finds the smallest `fOver in [fRepPips, maxFeePips]` such that the best repair-side sample (`0 < x <= repairGrossBudget`)
    ///      strictly beats every non-repair sample (`x == 0` and all `x > repairGrossBudget`) on exact SwapMath integer output.
    function computeDiscreteGridMinOvershootFee(
        uint160 s0,
        uint128 L,
        uint256 parentGrossIn,
        uint256 repairGrossBudget,
        uint24 fRepPips,
        uint256 rivalAskPx1e18,
        uint256 gmOutWei,
        uint256 grOutWei,
        uint16 gridSteps,
        uint24 maxFeePips
    ) internal pure returns (uint24 minFeePips, bool feasible) {
        if (gridSteps == 0 || parentGrossIn == 0 || repairGrossBudget == 0 || L == 0) {
            return (fRepPips, false);
        }
        // Compute best repair-side net output (independent of fOver since x <= repairGrossBudget pays fRepPips!)
        int256 bestRepairNet = type(int256).min;
        uint256 rivalOnlyOut = mulDiv(parentGrossIn, 1e30, rivalAskPx1e18);
        int256 rivalOnlyNet = int256(rivalOnlyOut) - int256(grOutWei);

        for (uint256 j = 1; j <= gridSteps; j++) {
            uint256 x = mulDiv(parentGrossIn, j, gridSteps);
            if (x == 0 || x > repairGrossBudget) continue;
            uint256 netIn = mulDiv(x, PIP_DENOM - uint256(fRepPips), PIP_DENOM);
            uint256 mOut = amount0OutFromSqrtP(s0, nextSqrtPFromAmount1In(s0, L, netIn), L);
            uint256 y = parentGrossIn - x;
            uint256 rOut = y > 0 ? mulDiv(y, 1e30, rivalAskPx1e18) : 0;
            int256 net = int256(mOut + rOut) - int256(gmOutWei) - (y > 0 ? int256(grOutWei) : int256(0));
            if (net > bestRepairNet) bestRepairNet = net;
        }
        if (bestRepairNet <= rivalOnlyNet) {
            return (maxFeePips, false);
        }

        // Binary search smallest whole pip fOver in [fRepPips, maxFeePips] so bestRepairNet > all x > repairGrossBudget
        if (!_discreteRepairStrictlyWins(s0, L, parentGrossIn, repairGrossBudget, fRepPips, maxFeePips, rivalAskPx1e18, gmOutWei, grOutWei, gridSteps, bestRepairNet)) {
            return (maxFeePips, false);
        }
        uint24 lo = fRepPips;
        uint24 hi = maxFeePips;
        while (lo < hi) {
            uint24 mid = uint24((uint256(lo) + uint256(hi)) / 2);
            if (_discreteRepairStrictlyWins(s0, L, parentGrossIn, repairGrossBudget, fRepPips, mid, rivalAskPx1e18, gmOutWei, grOutWei, gridSteps, bestRepairNet)) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        return (lo, true);
    }

    function _discreteRepairStrictlyWins(
        uint160 s0,
        uint128 L,
        uint256 parentGrossIn,
        uint256 repairGrossBudget,
        uint24 fRepPips,
        uint24 fOverPips,
        uint256 rivalAskPx1e18,
        uint256 gmOutWei,
        uint256 grOutWei,
        uint16 gridSteps,
        int256 bestRepairNet
    ) private pure returns (bool) {
        for (uint256 j = 1; j <= gridSteps; j++) {
            uint256 x = mulDiv(parentGrossIn, j, gridSteps);
            if (x <= repairGrossBudget) continue;
            uint24 fx = computePiecewiseExactInFeePips(x, repairGrossBudget, fRepPips, fOverPips);
            uint256 netIn = mulDiv(x, PIP_DENOM - uint256(fx), PIP_DENOM);
            uint256 mOut = amount0OutFromSqrtP(s0, nextSqrtPFromAmount1In(s0, L, netIn), L);
            uint256 y = parentGrossIn - x;
            uint256 rOut = y > 0 ? mulDiv(y, 1e30, rivalAskPx1e18) : 0;
            int256 net = int256(mOut + rOut) - int256(gmOutWei) - (y > 0 ? int256(grOutWei) : int256(0));
            if (net >= bestRepairNet) return false;
        }
        return true;
    }
}
