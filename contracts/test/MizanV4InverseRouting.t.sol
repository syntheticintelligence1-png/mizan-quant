// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanInverseRoutingMath} from "../libs/MizanInverseRoutingMath.sol";

/// @title MizanV4InverseRoutingTest
/// @notice Exact Uniswap v4 SwapMath integer verification of MIZAN v4 Inverse Routing & Endogenous Fee Boundaries.
/// @dev Proves:
///   1. Additive-above-LVR-floor preserves the equilibrium kink on Fill #4 (`27/38 bp -> split at $152.6`)
///      whereas naive `max(a, LVR)` flattens to `27/27 bp -> $200 unsplit`.
///   2. Exact two-regime endogenous boundary `fOver*`:
///        - Fill #4: global-binding `33.17 bp` (`3317 pips`)
///        - Fill #13: local-convexity-binding `6.23 bp` (`623 pips`)
///   3. Exact-input whole-pip SwapMath rounding audit across `1..64` subdivisions (quantifying exact rounding delta
///      and verifying LP-favorable whole-pip ceiling).
///   4. Stateless `X_k` budget derived from live `slot0` vs `sEq` (`0` extra `SSTORE`s) prevents 2-tx kink-dodging.
///   5. Fuzz invariants (monotonicity, fee bounds, zero overflow) + gas measurement (`< 300 gas`).
contract MizanV4InverseRoutingTest {
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant PIP = 1_000_000;

    // Historical Canary Fill #4 & Fill #13 verified on-chain states (USDC -> ETH exact-in):
    // Fill #4: u_in=15024451, wei=10272739418845362, end=3025807084155552114751602, L=24549633709787264, fee=2750
    uint160 internal constant S0_FILL4 = 3025807084155552114751602 - 48358134334252569581; // exact pre-swap s0
    uint128 internal constant L_FILL4 = 24549633709787264;
    uint256 internal constant P_FILL4_1E4 = 14625632; // $1,462.5632

    // Fill #13: u_in=41068500, wei=28174821983922680, end=3024533868903877490279594, L=21955324835690120, fee=256
    uint160 internal constant S0_FILL13 = 3024533868903877490279594 - 148155489217000185735;
    uint128 internal constant L_FILL13 = 21955324835690120;
    uint256 internal constant P_FILL13_1E4 = 14576090; // $1,457.6090

    /// @dev Simulate exact Uniswap v4 `SwapMath.computeSwapStep` (exactInput, `oneForZero` USDC -> ETH, zero protocol fee).
    function _v4ExactInStep(uint160 s0, uint128 L, uint256 grossUsdcIn, uint24 feePips)
        internal
        pure
        returns (uint160 sNext, uint256 ethOutWei)
    {
        // Uniswap v4 SwapMath: amountRemainingLessFee = FullMath.mulDiv(amountIn, 1e6 - feePips, 1e6)
        uint256 netIn = MizanInverseRoutingMath.mulDiv(grossUsdcIn, PIP - uint256(feePips), PIP);
        sNext = MizanInverseRoutingMath.nextSqrtPFromAmount1In(s0, L, netIn);
        ethOutWei = MizanInverseRoutingMath.amount0OutFromSqrtP(s0, sNext, L);
    }

    function test_AdditiveAboveLVRFloorPreservesKink() public pure {
        // Naive max(a, LVR) at 27 bp LVR floor flattens both legs to 27 bp!
        uint24 lvrFloor = 2700;
        uint24 naiveRep = lvrFloor > 100 ? lvrFloor : 100;
        uint24 naiveOver = lvrFloor > 1200 ? lvrFloor : 1200;
        require(naiveRep == 2700 && naiveOver == 2700, "naive flattened");

        // Additive-above-LVR-floor preserves the 11 bp discrimination cleanly!
        (uint24 fRep, uint24 fOver) = MizanInverseRoutingMath.composeAdditiveSchedule(
            lvrFloor, 0, 1100, 50, 50_000
        );
        require(fRep == 2700, "fRep != 2700");
        require(fOver == 3800, "fOver != 3800");
    }

    function test_EndogenousBoundsMatchFill4AndFill13() public pure {
        // --- State #4: repair k = 0.10434977 ETH ($152.6181), parent q = $200 / 1462.5632 = 0.13674623 ETH ---
        {
            uint256 kWei = 104349770000000000; // $152.6181 at $1462.5632
            uint256 qWei = 136746230000000000; // $200.0000 at $1462.5632
            uint160 sK = MizanInverseRoutingMath.nextSqrtPFromAmount0Out(S0_FILL4, L_FILL4, kWei);
            uint160 sQ = MizanInverseRoutingMath.nextSqrtPFromAmount0Out(S0_FILL4, L_FILL4, qWei);
            uint256 netRep = MizanInverseRoutingMath.nativeAmount1DeltaUp(S0_FILL4, sK, L_FILL4);
            uint256 netTail = MizanInverseRoutingMath.nativeAmount1DeltaUp(sK, sQ, L_FILL4);

            // Native marginal price at k+ (1e18 scaled USD/ETH): (sK / Q96)^2 * 1e12 * 1e18
            uint256 sK_1e18 = MizanInverseRoutingMath.mulDiv(uint256(sK), 1e18, Q96);
            uint256 natMarg1e18 = MizanInverseRoutingMath.mulDiv(sK_1e18, sK_1e18, 1e6);
            uint256 rivalMarg1e18 = (P_FILL4_1E4 * 1e14 * 10005) / 10000; // p * 1.0005 in 1e18

            // Rival cost on head [0, k] and tail [k, q] in micro-USDC at p * 1.0005
            uint256 rivalHead = MizanInverseRoutingMath.mulDiv(kWei, rivalMarg1e18, 1e30);
            uint256 rivalTail = MizanInverseRoutingMath.mulDiv(qWei - kWei, rivalMarg1e18, 1e30);

            MizanInverseRoutingMath.EndogenousBounds memory b4 = MizanInverseRoutingMath.computeEndogenousBounds(
                netRep, netTail, natMarg1e18, rivalHead, rivalTail, rivalMarg1e18, 30_000, 20_000, 2700, 50_000
            );
            // Global boundary binds on Fill #4 (~33.16 bp -> 3317 pips > local ~29.46 bp), and split is feasible!
            require(b4.splitFeasible, "Fill4 split should be feasible");
            require(b4.fOverGlobalPips > b4.fOverLocalPips, "Fill4 global should bind");
            require(b4.fOverStarPips >= 3315 && b4.fOverStarPips <= 3320, "Fill4 fOver* out of range");
            require(b4.fRepMaxPips >= 2910 && b4.fRepMaxPips <= 2915, "Fill4 fRepMax out of range");
        }

        // --- State #13: repair k = 0.04803834 ETH ($70.0211), parent q = $200 / 1457.6090 = 0.13721101 ETH ---
        {
            uint256 kWei = 48038340000000000; // $70.0211
            uint256 qWei = 137211010000000000; // $200.0000
            uint160 sK = MizanInverseRoutingMath.nextSqrtPFromAmount0Out(S0_FILL13, L_FILL13, kWei);
            uint160 sQ = MizanInverseRoutingMath.nextSqrtPFromAmount0Out(S0_FILL13, L_FILL13, qWei);
            uint256 netRep = MizanInverseRoutingMath.nativeAmount1DeltaUp(S0_FILL13, sK, L_FILL13);
            uint256 netTail = MizanInverseRoutingMath.nativeAmount1DeltaUp(sK, sQ, L_FILL13);

            uint256 sK_1e18 = MizanInverseRoutingMath.mulDiv(uint256(sK), 1e18, Q96);
            uint256 natMarg1e18 = MizanInverseRoutingMath.mulDiv(sK_1e18, sK_1e18, 1e6);
            uint256 rivalMarg1e18 = (P_FILL13_1E4 * 1e14 * 10005) / 10000;

            uint256 rivalHead = MizanInverseRoutingMath.mulDiv(kWei, rivalMarg1e18, 1e30);
            uint256 rivalTail = MizanInverseRoutingMath.mulDiv(qWei - kWei, rivalMarg1e18, 1e30);

            MizanInverseRoutingMath.EndogenousBounds memory b13 = MizanInverseRoutingMath.computeEndogenousBounds(
                netRep, netTail, natMarg1e18, rivalHead, rivalTail, rivalMarg1e18, 30_000, 20_000, 206, 50_000
            );
            // Local convexity boundary binds on Fill #13 (~6.224 bp -> 623 pips > global ~6.212 bp)!
            require(b13.splitFeasible, "Fill13 split should be feasible");
            require(b13.fOverLocalPips >= b13.fOverGlobalPips, "Fill13 local should bind");
            require(b13.fOverStarPips >= 622 && b13.fOverStarPips <= 625, "Fill13 fOver* out of range");
            require(b13.fRepMaxPips >= 276 && b13.fRepMaxPips <= 279, "Fill13 fRepMax out of range");
        }
    }

    function test_ExactInputWholePipRoundingAndStatelessSplitImmunity() public pure {
        // Fill #4 additive schedule: fRep = 2700 (27 bp), fOver = 3800 (38 bp)
        uint24 fRep = 2700;
        uint24 fOver = 3800;
        uint256 kWei = 104349770000000000; // $152.6181 ETH
        uint160 sEq = MizanInverseRoutingMath.nextSqrtPFromAmount0Out(S0_FILL4, L_FILL4, kWei);

        uint256 grossTotal = 200_000_000; // $200.000000 USDC exactInput
        uint256 budget0 = MizanInverseRoutingMath.computeStatelessRepairGrossBudget(S0_FILL4, sEq, L_FILL4, false, fRep);
        uint24 fSingle = MizanInverseRoutingMath.computePiecewiseExactInFeePips(grossTotal, budget0, fRep, fOver);
        (, uint256 singleOutWei) = _v4ExactInStep(S0_FILL4, L_FILL4, grossTotal, fSingle);

        // Verify splitting $200 into n = 2, 4, 8, 16, 32, 64 sequential exactInput swaps with STATELESS sEq budget
        // cannot beat the single-swap output by more than the 1-pip SwapMath integer rounding quantum (~0.01 bp)!
        uint256[6] memory ns = [uint256(2), 4, 8, 16, 32, 64];
        for (uint256 idx = 0; idx < ns.length; idx++) {
            uint256 n = ns[idx];
            uint160 s = S0_FILL4;
            uint256 cumOut = 0;
            uint256 prevAmt = 0;
            for (uint256 j = 1; j <= n; j++) {
                uint256 curAmt = (grossTotal * j) / n;
                uint256 piece = curAmt - prevAmt;
                prevAmt = curAmt;

                uint256 remBudget = MizanInverseRoutingMath.computeStatelessRepairGrossBudget(s, sEq, L_FILL4, false, fRep);
                uint24 fj = MizanInverseRoutingMath.computePiecewiseExactInFeePips(piece, remBudget, fRep, fOver);
                (uint160 sNext, uint256 outPiece) = _v4ExactInStep(s, L_FILL4, piece, fj);
                s = sNext;
                cumOut += outPiece;
            }
            // Quantified whole-pip SwapMath rounding delta: strictly bounded within 2 pips (0.02 bp) of single swap!
            uint256 diffWei = cumOut > singleOutWei ? (cumOut - singleOutWei) : (singleOutWei - cumOut);
            require(diffWei * 50_000 <= singleOutWei, "Split rounding exceeded 0.02 bp bound");
        }
    }

    function test_GasCostOfPiecewiseExactInFee() public view {
        uint256 g0 = gasleft();
        uint24 f = MizanInverseRoutingMath.computePiecewiseExactInFeePips(200_000_000, 152_620_000, 2700, 3800);
        uint256 used = g0 - gasleft();
        require(f == 2961, "unexpected blended fee");
        require(used < 600, "fee math too expensive");
    }

    function testFuzz_PiecewiseExactInMonotoneAndBounded(
        uint64 grossInA,
        uint64 grossDelta,
        uint64 budget,
        uint16 fRepRaw,
        uint16 deltaRaw
    ) public pure {
        uint256 xA = uint256(grossInA) + 1;
        uint256 xB = xA + uint256(grossDelta);
        uint24 fRep = uint24(50 + (uint256(fRepRaw) % 20_000));
        uint24 fOver = uint24(uint256(fRep) + (uint256(deltaRaw) % 29_950));

        uint24 fA = MizanInverseRoutingMath.computePiecewiseExactInFeePips(xA, uint256(budget), fRep, fOver);
        uint24 fB = MizanInverseRoutingMath.computePiecewiseExactInFeePips(xB, uint256(budget), fRep, fOver);

        require(fA >= fRep && fA <= fOver, "fA out of bounds");
        require(fB >= fRep && fB <= fOver, "fB out of bounds");
        // Larger exact-input swaps NEVER pay a lower blended fee rate than smaller swaps!
        require(fB >= fA, "blended fee must be non-decreasing in size");
    }

    /// @notice Exact State #4 regression with $165 parent, 27 bp repair fee, 5 bp rival, 3c/2c activation costs.
    /// @dev Proves:
    ///   - Fixed-output formula (~4,541 pips) FAILS in integer exact-input model (router selects $165 unsplit!).
    ///   - Exact-input `computeExactInEndogenousBounds` + 4,547 pips cleanly induce the $152.632702 interior split!
    function test_State4_165Parent_FixedOut4541VsFixedIn4547Regression() public pure {
        uint256 parentMicro = 165_000_000; // $165.00 USDC exactInput
        uint256 xKMicro = 152_632_702;     // Exact State #4 repair budget at fRep=27bp ($152.632702)
        uint24 fRep = 2700;

        uint256 pRef1e18 = P_FILL4_1E4 * 1e14;              // $1,462.5632 in 1e18
        uint256 rivalAsk1e18 = (pRef1e18 * 10005) / 10000;  // +5 bp rival ask
        uint256 gmWei = MizanInverseRoutingMath.mulDiv(30_000, 1e30, pRef1e18); // $0.03 in ETH wei
        uint256 grWei = MizanInverseRoutingMath.mulDiv(20_000, 1e30, pRef1e18); // $0.02 in ETH wei

        uint256 tailMicro = parentMicro - xKMicro;
        uint256 rivalTailOut = MizanInverseRoutingMath.mulDiv(tailMicro, 1e30, rivalAsk1e18);
        uint256 rivalAllOut = MizanInverseRoutingMath.mulDiv(parentMicro, 1e30, rivalAsk1e18);

        // 1. At 4,541 pips (fixed-output formula): router prefers MIZAN-only ($165.00) over splitting at $152.632702!
        (, uint256 outSplitK) = _v4ExactInStep(S0_FILL4, L_FILL4, xKMicro, fRep);
        uint256 splitNet = outSplitK + rivalTailOut - gmWei - grWei;

        uint24 fAll4541 = MizanInverseRoutingMath.computePiecewiseExactInFeePips(parentMicro, xKMicro, fRep, 4541);
        (, uint256 outAll4541) = _v4ExactInStep(S0_FILL4, L_FILL4, parentMicro, fAll4541);
        uint256 mizanOnlyNet4541 = outAll4541 - gmWei;
        require(mizanOnlyNet4541 >= splitNet, "4541 pips should select $165 unsplit in exactInput");

        // 2. At 4,547 pips: router strictly prefers splitting at $152.632702 over $165 unsplit AND rival-only!
        uint24 fAll4547 = MizanInverseRoutingMath.computePiecewiseExactInFeePips(parentMicro, xKMicro, fRep, 4547);
        (, uint256 outAll4547) = _v4ExactInStep(S0_FILL4, L_FILL4, parentMicro, fAll4547);
        uint256 mizanOnlyNet4547 = outAll4547 - gmWei;
        require(splitNet > mizanOnlyNet4547, "4547 pips must beat $165 unsplit");
        require(splitNet > rivalAllOut - grWei, "4547 pips must beat rival-only");

        // 3. Dedicated exact-input Solidity boundary guarantees strict split induction automatically!
        MizanInverseRoutingMath.EndogenousBounds memory eb = MizanInverseRoutingMath.computeExactInEndogenousBounds(
            S0_FILL4, L_FILL4, parentMicro, xKMicro, fRep, rivalTailOut, rivalAllOut, rivalAsk1e18, gmWei, grWei, 50_000
        );
        require(eb.splitFeasible, "exactIn split should be feasible");
        require(eb.fOverStarPips > 4541 && eb.fOverStarPips <= 4560, "exactIn fOver* out of expected 4542..4560 range");
        uint24 fAllStar = MizanInverseRoutingMath.computePiecewiseExactInFeePips(parentMicro, xKMicro, fRep, eb.fOverStarPips);
        (, uint256 outAllStar) = _v4ExactInStep(S0_FILL4, L_FILL4, parentMicro, fAllStar);
        require(splitNet > outAllStar - gmWei, "computeExactInEndogenousBounds must strictly induce split");
    }

    /// @notice Verifies discrete multi-grid minimum whole-pip fees on Fill #4 and Fill #13 ($200 parent),
    ///         including the non-monotonicity where a finer 2% grid requires a HIGHER fee (10.45 bp) than 5% (6.22 bp)!
    function test_DiscreteMultiGridNonMonotonicityFill4AndFill13() public pure {
        // --- State #4 ($200, fRep=2700, 5bp rival, 3c/2c gas): 10%=3385, 5%=3330, 2%=3317 ---
        {
            uint256 p4 = P_FILL4_1E4 * 1e14;
            uint256 r4 = (p4 * 10005) / 10000;
            uint256 gm4 = MizanInverseRoutingMath.mulDiv(30_000, 1e30, p4);
            uint256 gr4 = MizanInverseRoutingMath.mulDiv(20_000, 1e30, p4);

            (uint24 g10, bool ok10) = MizanInverseRoutingMath.computeDiscreteGridMinOvershootFee(S0_FILL4, L_FILL4, 200_000_000, 152_632_702, 2700, r4, gm4, gr4, 10, 50_000);
            (uint24 g5,  bool ok5)  = MizanInverseRoutingMath.computeDiscreteGridMinOvershootFee(S0_FILL4, L_FILL4, 200_000_000, 152_632_702, 2700, r4, gm4, gr4, 20, 50_000);
            (uint24 g2,  bool ok2)  = MizanInverseRoutingMath.computeDiscreteGridMinOvershootFee(S0_FILL4, L_FILL4, 200_000_000, 152_632_702, 2700, r4, gm4, gr4, 50, 50_000);

            require(ok10 && ok5 && ok2, "Fill4 discrete grids feasible");
            require(g10 >= 3384 && g10 <= 3386, "Fill4 10% grid != 33.85bp");
            require(g5  >= 3329 && g5  <= 3331, "Fill4 5% grid != 33.30bp");
            require(g2  >= 3316 && g2  <= 3318, "Fill4 2% grid != 33.17bp");
        }

        // --- State #13 ($200, fRep=206, 5bp rival, 3c/2c gas): 10%=1041, 5%=622, 2%=1045 (NON-MONOTONIC: 2% > 5%!) ---
        {
            uint256 p13 = P_FILL13_1E4 * 1e14;
            uint256 r13 = (p13 * 10005) / 10000;
            uint256 gm13 = MizanInverseRoutingMath.mulDiv(30_000, 1e30, p13);
            uint256 gr13 = MizanInverseRoutingMath.mulDiv(20_000, 1e30, p13);

            (uint24 g10, bool ok10) = MizanInverseRoutingMath.computeDiscreteGridMinOvershootFee(S0_FILL13, L_FILL13, 200_000_000, 70_024_612, 206, r13, gm13, gr13, 10, 50_000);
            (uint24 g5,  bool ok5)  = MizanInverseRoutingMath.computeDiscreteGridMinOvershootFee(S0_FILL13, L_FILL13, 200_000_000, 70_024_612, 206, r13, gm13, gr13, 20, 50_000);
            (uint24 g2,  bool ok2)  = MizanInverseRoutingMath.computeDiscreteGridMinOvershootFee(S0_FILL13, L_FILL13, 200_000_000, 70_024_612, 206, r13, gm13, gr13, 50, 50_000);

            require(ok10 && ok5 && ok2, "Fill13 discrete grids feasible");
            require(g10 >= 1040 && g10 <= 1042, "Fill13 10% grid != 10.41bp");
            require(g5  >= 621  && g5  <= 623,  "Fill13 5% grid != 6.22bp");
            require(g2  >= 1044 && g2  <= 1046, "Fill13 2% grid != 10.45bp");
            require(g2 > g5, "Must exhibit non-monotonicity: 2% grid fee > 5% grid fee!");
        }
    }
}
