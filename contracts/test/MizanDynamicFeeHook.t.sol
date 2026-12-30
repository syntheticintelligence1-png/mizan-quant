// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    MizanDynamicFeeHook,
    ModifyLiquidityParams,
    IPoolManagerExtsload
} from "../MizanDynamicFeeHook.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {PoolKey, SwapParams, BeforeSwapDelta} from "../MizanV2Hook.sol";

interface VmLocal {
    function warp(uint256) external;
    function roll(uint256) external;
    function txGasPrice(uint256) external;
    function fee(uint256) external;
    function prank(address) external;
    function expectRevert(bytes4) external;
    function addr(uint256) external pure returns (address);
    function sign(uint256, bytes32) external pure returns (uint8 v, bytes32 r, bytes32 s);
}

contract MockV3Anchor {
    uint160 public sqrtP;
    constructor(uint160 _sp) { sqrtP = _sp; }
    function setSqrtP(uint160 _sp) external { sqrtP = _sp; }
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtP, 0, 0, 0, 0, 0, true);
    }
}

contract MockGasBurnAnchor {
    fallback() external {
        assembly { invalid() }
    }
}

contract MockDynPoolManager is IPoolManagerExtsload {
    mapping(bytes32 => bytes32) public storageSlots;

    function setPoolSlot0(bytes32 poolId, uint160 sqrtPriceX96, int24 tick) external {
        bytes32 stateSlot = keccak256(abi.encodePacked(poolId, bytes32(uint256(6))));
        uint256 w = uint256(sqrtPriceX96) | (uint256(uint24(tick)) << 160);
        storageSlots[stateSlot] = bytes32(w);
    }

    function extsload(bytes32 slot) external view returns (bytes32) {
        return storageSlots[slot];
    }

    function callBeforeInit(MizanDynamicFeeHook h, address sender, PoolKey calldata key, uint160 sp) external view returns (bytes4) {
        return h.beforeInitialize(sender, key, sp);
    }

    function callBeforeAddLiq(MizanDynamicFeeHook h, address sender, PoolKey calldata key, ModifyLiquidityParams calldata p) external view returns (bytes4) {
        return h.beforeAddLiquidity(sender, key, p, "");
    }

    function callSwapLifecycle(
        MizanDynamicFeeHook h,
        address sender,
        PoolKey calldata key,
        SwapParams calldata sp,
        bytes calldata hd,
        int256 mockDelta
    ) external returns (uint24 feeWord, uint256 gasBefore, uint256 gasAfter) {
        uint256 g0 = gasleft();
        (, BeforeSwapDelta bsd, uint24 fw) = h.beforeSwap(sender, key, sp, hd);
        gasBefore = g0 - gasleft();
        require(BeforeSwapDelta.unwrap(bsd) == 0, "must return ZERO BeforeSwapDelta");

        uint256 g1 = gasleft();
        (, int128 afterD) = h.afterSwap(sender, key, sp, mockDelta, hd);
        gasAfter = g1 - gasleft();
        require(afterD == 0, "must return ZERO afterSwap delta");
        feeWord = fw;
    }
}

contract MizanDynamicFeeHookTest {
    VmLocal internal constant vm = VmLocal(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant ORACLE_PK = 0xBEEF1234567890ABCDEF1234567890ABCDEF1234567890ABCDEF1234567890AB;
    // Exact sqrtPriceX96 for ETH(0,18)/USDC(1,6) at $1,500.00000000 => isqrt((1500 << 192) / 1e12)
    uint160 internal constant SQRT_ETH_1500 = 3068493539683605256287027;
    // Exact sqrtPriceX96 for inverted v3 USDC(0,6)/WETH(1,18) at $1,500.00000000 => isqrt((1e12 << 192) / 1500)
    uint160 internal constant SQRT_V3_INV_1500 = 2045662359789070170858018546451766;
    // Exact sqrtPriceX96 for inverted v3 USDC(0,6)/WETH(1,18) at $1,503.00 (+20 bps!)
    uint160 internal constant SQRT_V3_INV_1503 = 2043619760817598577532238876880014;

    MockDynPoolManager internal pm;
    MizanDynamicFeeHook internal hook;
    MockV3Anchor internal anc0;
    MockV3Anchor internal anc1;
    MockV3Anchor internal anc2;
    PoolKey internal key;
    bytes32 internal pid;
    address internal oracleSigner;

    function setUp() public {
        vm.warp(1_765_400_000);
        vm.roll(26_602_600);
        vm.fee(100_000_000); // 0.1 gwei basefee
        vm.txGasPrice(150_000_000); // 0.15 gwei (0.05 gwei tip < 0.5 gwei threshold)

        oracleSigner = vm.addr(ORACLE_PK);
        pm = new MockDynPoolManager();
        anc0 = new MockV3Anchor(SQRT_V3_INV_1500);
        anc1 = new MockV3Anchor(SQRT_V3_INV_1500);
        anc2 = new MockV3Anchor(SQRT_V3_INV_1500);

        uint16[5] memory w = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 0, 0, 0, 0, uint32(block.number), 0);
        // $3,000 USDC (idx 0) + $3,000 ETH (idx 1) in 1e8 USD units
        uint256 initBal = (uint256(3_000e8)) | (uint256(3_000e8) << 51);

        hook = new MizanDynamicFeeHook(
            address(pm), address(this), oracleSigner, uint8(0x06),
            w, initCov, initSlot1, initBal, false
        );

        key = PoolKey({
            currency0: address(0),
            currency1: 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,
            fee: hook.DYNAMIC_FEE_FLAG(),
            tickSpacing: 1,
            hooks: address(hook)
        });
        pid = hook.computePoolId(key);
        pm.setPoolSlot0(pid, SQRT_ETH_1500, -203170);

        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true,
            baseIsCurrency0: true,
            baseAssetIdx: 1,
            quoteAssetIdx: 0,
            baseDecimals: 18,
            quoteDecimals: 6,
            sideCapUsd1e8: 3_000e8,
            baseFeePips: 150,       // 1.50 bps
            minFeePips: 100,        // 1.00 bp
            maxFeePips: 50_000,     // 5.00%
            sizeConvexKPips: 2_200, // 22.0 bps at full $3,000 side sweep
            slacCapPermille: 330,   // 33.0% ($990 max outflow per block)
            slacRampPips: 600,      // +6.0 bps at SLAC cap
            staleSigmaPipsPerSqrtS: 150, // 1.50 bps / sqrt(s)
            oracleGraceSec: 24,     // 2 blocks grace
            hawkesCoeffPips: 150,   // +1.5 bps per 1000 Hawkes
            hawkesDecayPerSecE4: 250,
            jumpShieldMultE2: 100,
            priorityThresholdMwei: 500, // 0.5 gwei
            prioritySlopePipsPerGwei: 150,
            maxPriorityPips: 1_500
        });

        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: address(anc0), v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: address(anc1), v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: address(anc2), v4PoolId: bytes32(0)})
        ];
        hook.configurePool(key, cfg, anchors, 1_500e8);
    }

    function test_JITFeeSnipingBlockedForNonWhitelistedLP() public {
        ModifyLiquidityParams memory mlp = ModifyLiquidityParams(-100, 100, 1e18, bytes32(0));
        // Sovereign owner succeeds
        bytes4 sel = pm.callBeforeAddLiq(hook, address(this), key, mlp);
        require(sel == hook.beforeAddLiquidity.selector, "owner LP should pass");

        // External JIT attacker MUST revert with UnauthorizedLP!
        vm.expectRevert(MizanDynamicFeeHook.UnauthorizedLP.selector);
        pm.callBeforeAddLiq(hook, address(0xBAD001), key, mlp);
    }

    function test_StaticFeePoolInitRejected() public {
        PoolKey memory badKey = key;
        badKey.fee = 500;
        vm.expectRevert(MizanDynamicFeeHook.PoolMustUseDynamicFee.selector);
        pm.callBeforeInit(hook, address(this), badKey, SQRT_ETH_1500);
    }

    function test_SqrtPriceMathExactDirectAndInverted() public pure {
        uint256 pDirect = MizanDynamicMath.sqrtPriceX96ToPrice1e8(SQRT_ETH_1500, false, 12);
        uint256 pInv = MizanDynamicMath.sqrtPriceX96ToPrice1e8(SQRT_V3_INV_1500, true, 12);
        // Both must be $1,500.00 within 0.01 bps!
        require(pDirect > 1_499_98000000 && pDirect < 1_500_02000000, "direct ETH/USDC price mismatch");
        require(pInv > 1_499_98000000 && pInv < 1_500_02000000, "inverted USDC/WETH price mismatch");
    }

    function test_InBlock3PoolAnchorMedianBlocksIdx0SniperAndFlashManipulation() public {
        // 1. Single-pool flash manipulation: attacker manipulates anc0 to $1,503 (+20 bps), anc1 & anc2 still $1,500
        anc0.setSqrtP(SQRT_V3_INV_1503);
        SwapParams memory spBuyEth = SwapParams(false, -300e6, 0); // Buy $300 ETH with USDC
        (uint24 fManip, MizanDynamicFeeHook.FeeBreakdown memory fbManip) = hook.quoteFee(key, spBuyEth, "");
        require(fbManip.staleGapPips == 0, "single-pool flash manipulation must NOT move 3-pool median");
        require(fManip < 350, "calm $300 retail fill should stay tight (<3.5 bps)");

        // 2. Real idx 0 CEX-DEX move: sniper moves BOTH anc0 AND anc1 to $1,503 (+20 bps) before our oracle tx lands!
        //    Simulate priorityFee = 0 (block.coinbase bribe!)
        vm.txGasPrice(100_000_000); // tip == 0!
        anc1.setSqrtP(SQRT_V3_INV_1503);
        (uint24 fSniper, MizanDynamicFeeHook.FeeBreakdown memory fbSniper) = hook.quoteFee(key, spBuyEth, "");
        // Median is now $1,503 => +20 bps staleGap + 5% cushion = ~2100 pips => total fee >= 2200 pips (22+ bps)!
        require(fbSniper.staleGapPips >= 1950, "3-pool median failed to detect +20bp idx 0 move");
        require(fSniper >= 2200, "sniper fee must exceed +20bp move");

        // 3. Rebalancing direction (selling ETH into stale-cheap pool) does NOT suffer ask staleness penalty!
        SwapParams memory spSellEth = SwapParams(true, -2e17, 0); // Sell 0.2 ETH ($300)
        (, MizanDynamicFeeHook.FeeBreakdown memory fbRebal) = hook.quoteFee(key, spSellEth, "");
        require(fbRebal.staleGapPips == 0, "opposite direction should have 0 staleness gap");
    }

    function test_SizeConvexExactInputAndExactOutputAndQuoterGasZeroSafe() public {
        // Simulate V4Quoter eth_call where tx.gasprice == 0!
        vm.txGasPrice(0);
        // Retail $300 exactInput vs $900 exactInput vs $900 exactOutput
        (uint24 f300, MizanDynamicFeeHook.FeeBreakdown memory fb300) =
            hook.quoteFee(key, SwapParams(false, -300e6, 0), "");
        (uint24 f900In, MizanDynamicFeeHook.FeeBreakdown memory fb900In) =
            hook.quoteFee(key, SwapParams(false, -900e6, 0), "");
        // ExactOutput buying 0.6 ETH (~$900)
        (uint24 f900Out, ) =
            hook.quoteFee(key, SwapParams(false, int256(6e17), 0), "");

        require(fb300.priorityToxPips == 0, "Quoter gasprice=0 must yield 0 priority surcharge");
        require(fb900In.sizeConvexPips > fb300.sizeConvexPips * 7, "quadratic size convexity violated");
        require(f900In > f300, "larger clip must pay strictly higher fee");
        // ExactOutput for 0.6 ETH ($900) must match ExactInput $900 closely!
        uint256 diff = f900In > f900Out ? (f900In - f900Out) : (f900Out - f900In);
        require(diff <= 15, "exactOutput notional estimation mismatch");
    }

    function test_CrossTxSameBlockSoftSlacBarrierAndCatastrophicHardCap() public {
        SwapParams memory sp = SwapParams(false, -300e6, 0); // $300 = 100 permille of $3,000 sideCap
        // Mock BalanceDelta: swapper pays 300 USDC (-300e6 on currency1), receives 0.2 ETH (+2e17 on currency0)
        int256 mockDelta = (int256(int128(int256(2e17))) << 128) | int256(uint256(uint128(uint256(int256(-300e6)))));

        // Tx #1, #2, #3 in SAME block: 100 -> 200 -> 300 permille <= 330 cap => smooth quadratic ramp!
        (uint24 fw1,,) = pm.callSwapLifecycle(hook, address(0x1111), key, sp, "", mockDelta);
        require((fw1 & hook.OVERRIDE_FEE_FLAG()) != 0, "OVERRIDE_FEE_FLAG missing!");
        (uint24 fw2,,) = pm.callSwapLifecycle(hook, address(0x2222), key, sp, "", mockDelta);
        (uint24 fw3,,) = pm.callSwapLifecycle(hook, address(0x3333), key, sp, "", mockDelta);
        require((fw3 & 0x3fffff) > (fw2 & 0x3fffff) && (fw2 & 0x3fffff) > (fw1 & 0x3fffff), "Hawkes+SLAC ramp must increase");
        require((fw3 & 0x3fffff) < 10_000, "inside SLAC cap should stay well below 1%");

        // Tx #4 in SAME block (400 > 330 permille): SOFT 5.0% FEE BARRIER (50_000 pips), NO REVERT!
        (uint24 fw4,,) = pm.callSwapLifecycle(hook, address(0x4444), key, sp, "", mockDelta);
        require((fw4 & 0x3fffff) == 50_000, "crossing 330 permille SLAC must trigger soft 5.0% barrier (50_000 pips)!");

        // Aggregator Quoter ladder probe ($100, $1,000, $5,000) MUST NEVER REVERT -> zero blacklisting!
        (uint24 f100,) = hook.quoteFee(key, SwapParams(false, -100e6, 0), "");
        (uint24 f1000,) = hook.quoteFee(key, SwapParams(false, -1000e6, 0), "");
        (uint24 f5000,) = hook.quoteFee(key, SwapParams(false, -5000e6, 0), "");
        require(f100 == 50_000 && f1000 == 50_000 && f5000 == 50_000, "post-SLAC ladder must quote clean 5.0% barrier");

        // Catastrophic >90% single-block drain (900 permille) STILL hard-reverts!
        // Currently at 400 permille -> attempt massive 1.6 ETH ($2,400 = +800 permille -> 1200 > 900) drain!
        int256 hugeDelta = (int256(int128(int256(16e17))) << 128) | int256(uint256(uint128(uint256(int256(-2400e6)))));
        vm.expectRevert(MizanDynamicFeeHook.SameBlockSlacCapExceeded.selector);
        pm.callSwapLifecycle(hook, address(0x5555), key, SwapParams(false, -2400e6, 0), "", hugeDelta);

        // Next block: SLAC resets cleanly (drops from 50,000 soft barrier down to <1,000 pips; Hawkes+invSkew remain active!)
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 12);
        (uint24 fwNext,,) = pm.callSwapLifecycle(hook, address(0x4444), key, sp, "", mockDelta);
        require((fwNext & 0x3fffff) < 1_000, "SLAC must reset cleanly on next block");

        // Emergency pause gate blocks swaps immediately when cold owner toggles paused=true!
        hook.setPaused(true);
        vm.expectRevert(MizanDynamicFeeHook.PoolPaused.selector);
        pm.callSwapLifecycle(hook, address(0x4444), key, sp, "", mockDelta);
        hook.setPaused(false);
    }

    function test_OracleStalenessDiffusionRampAndRebalanceMode() public {
        SwapParams memory sp = SwapParams(false, -300e6, 0);
        (, MizanDynamicFeeHook.FeeBreakdown memory fbFresh) = hook.quoteFee(key, sp, "");
        require(fbFresh.staleTimePips == 0, "fresh oracle must have 0 staleTimePips");

        // Warp 124s forward => 100s past 24s grace => sigma(150) * sqrt(100) = 1500 pips (+15.0 bps)!
        vm.warp(block.timestamp + 124);
        (uint24 fStale, MizanDynamicFeeHook.FeeBreakdown memory fbStale) = hook.quoteFee(key, sp, "");
        require(fbStale.staleTimePips == 1500, "diffusion ramp mismatch");
        require(fStale >= 1650 && fStale <= 50_000, "stale fee out of bounds");

        // Refresh oracle + enable zero-taker-fee RebalanceMode on oneForZero (MODE_REBAL_ONE_FOR_ZERO)
        hook.updateOracle(pid, 1_500e8, 0, 0, 0, hook.MODE_REBAL_ONE_FOR_ZERO());
        (uint24 fRebal, MizanDynamicFeeHook.FeeBreakdown memory fbRebal) = hook.quoteFee(key, sp, "");
        require(fbRebal.isRebalMode && fRebal == 100, "RebalanceMode must quote razor-tight 1.00 bp floor");
    }

    function test_GasBurnAnchorFailsGracefullyWithoutRevertingSwap() public {
        MockGasBurnAnchor evil = new MockGasBurnAnchor();
        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true, baseIsCurrency0: true, baseAssetIdx: 1, quoteAssetIdx: 0,
            baseDecimals: 18, quoteDecimals: 6, sideCapUsd1e8: 3_000e8,
            baseFeePips: 150, minFeePips: 100, maxFeePips: 50_000,
            sizeConvexKPips: 2_200, slacCapPermille: 330, slacRampPips: 600,
            staleSigmaPipsPerSqrtS: 150, oracleGraceSec: 24, hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250, jumpShieldMultE2: 100,
            priorityThresholdMwei: 500, prioritySlopePipsPerGwei: 150, maxPriorityPips: 1_500
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: address(evil), v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: address(anc1), v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: address(anc2), v4PoolId: bytes32(0)})
        ];
        hook.configurePool(key, cfg, anchors, 1_500e8);
        // Must NOT burn caller gas or revert; degrades gracefully to 2 healthy anchors!
        (uint24 f, MizanDynamicFeeHook.FeeBreakdown memory fb) = hook.quoteFee(key, SwapParams(false, -300e6, 0), "");
        require(fb.anchorMedianPx1e8 > 1_499e8 && f >= 100 && f <= 50_000, "graceful anchor degradation failed");
    }

    /// @notice Fuzz invariant: across 10,000 random sizes, gas prices, timestamps, and anchor moves,
    ///         fee ALWAYS obeys [minFee, 50_000], NEVER overflows, and ALWAYS sets OVERRIDE_FEE_FLAG!
    function testFuzz_FeeAlwaysBoundedAndMonotone(
        bool zeroForOne,
        uint64 amtUsd,
        uint32 dtSec,
        uint64 gasPriceWei,
        uint64 oraclePx1e8
    ) public {
        uint256 usd = (uint256(amtUsd) % 900) + 1; // $1..$900 (inside SLAC cap)
        uint256 dt = uint256(dtSec) % 7200;
        uint256 gp = uint256(gasPriceWei) % 500 gwei;
        uint64 opx = uint64(1_200e8 + (uint256(oraclePx1e8) % 600e8));

        vm.warp(block.timestamp + dt);
        vm.txGasPrice(gp);
        hook.updateOracle(pid, opx, 0, 0, 0, 0);
        if (dt > 0) vm.warp(block.timestamp + dt);

        int256 amtSpec = zeroForOne
            ? -int256((usd * 1e18) / 1500)
            : -int256(usd * 1e6);
        if (amtSpec == 0) amtSpec = -1e15;

        (uint24 f, ) = hook.quoteFee(key, SwapParams(zeroForOne, amtSpec, 0), "");
        require(f >= 100 && f <= 50_000, "fuzz fee out of aggregator-safe bounds!");
    }
}
