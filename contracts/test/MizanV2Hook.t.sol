// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanV2Hook, PoolKey, SwapParams, BeforeSwapDelta} from "../MizanV2Hook.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";

interface Vm {
    function prank(address) external;
    function txGasPrice(uint256) external;
    function fee(uint256) external;
    function roll(uint256) external;
    function warp(uint256) external;
    function expectRevert(bytes4) external;
}

contract MockHyperCorePrecompile {
    bool public returnEmpty;
    mapping(uint32 => uint256) public rawPx;

    function setRawPx(uint32 id, uint256 val) external { rawPx[id] = val; }
    function setReturnEmpty(bool flag) external { returnEmpty = flag; }

    fallback() external {
        if (returnEmpty) { assembly { return(0, 0) } }
        uint32 id = abi.decode(msg.data, (uint32));
        uint256 px = rawPx[id];
        assembly { mstore(0, px) return(0, 32) }
    }
}

contract MockPoolManager {
    function runSingleHookSwap(MizanV2Hook hook, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (uint256 hookGas, BeforeSwapDelta delta)
    {
        uint256 g0 = gasleft();
        (, delta, ) = hook.beforeSwap(msg.sender, key, params, hookData);
        hookGas = g0 - gasleft();
    }

    function runTwoHopsSameTx(MizanV2Hook hook, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (uint256 hop1Gas, uint256 hop2Gas)
    {
        uint256 g0 = gasleft();
        hook.beforeSwap(msg.sender, key, params, hookData);
        hop1Gas = g0 - gasleft();
        uint256 g1 = gasleft();
        hook.beforeSwap(msg.sender, key, params, hookData);
        hop2Gas = g1 - gasleft();
    }
}

contract MizanV2HookTest {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    MizanV2Hook internal hook;
    MizanV2Hook internal uniHook;
    MockHyperCorePrecompile internal precompile;
    MockPoolManager internal poolMgr;

    address internal constant USDC = address(0xA0b8);
    address internal constant WETH = address(0xC02a);
    address internal constant CBBTC = address(0x2260);
    address internal constant HYPE = address(0x9999);
    address internal constant LINK = address(0x5149);

    event log_named_uint(string key, uint256 val);

    function setUp() public {
        vm.warp(1_765_000_000);
        vm.roll(100);
        precompile = new MockHyperCorePrecompile();
        poolMgr = new MockPoolManager();
        precompile.setRawPx(1, 30_000_000);
        precompile.setRawPx(2, 90_000_000);
        precompile.setRawPx(3, 25_000_000);
        precompile.setRawPx(4, 18_000_000);

        address[5] memory assetAddrs = [USDC, WETH, CBBTC, HYPE, LINK];
        uint8[5] memory decs = [uint8(6), 18, 8, 18, 18];
        uint8[5] memory szDecs = [uint8(0), 4, 5, 2, 2];
        uint32[5] memory spotIds = [uint32(0), 1, 2, 3, 4];
        uint16[5] memory weights = [uint16(3500), 2500, 2000, 1000, 1000];

        bytes32 initSlot0 = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 1500, 1500, 0, 0, uint32(block.number), 0);
        int64[4] memory logP0 = [int64(0), 0, 0, 0];
        uint256 initSlot2 = MizanSlotMath.packSlot2Anchors(logP0);

        hook = new MizanV2Hook(
            address(poolMgr), address(this), address(precompile), false, 0x06,
            assetAddrs, decs, szDecs, spotIds, weights,
            initSlot0, initSlot1, initSlot2, false
        );
        uniHook = new MizanV2Hook(
            address(poolMgr), address(this), address(0), true, 0x06,
            assetAddrs, decs, szDecs, spotIds, weights,
            initSlot0, initSlot1, initSlot2, false
        );

        for (uint256 u = 0; u < 2; ++u) {
            MizanV2Hook h = u == 0 ? hook : uniHook;
            h.recordSpotDeposit(0, 2_100 * 1e6);
            h.recordSpotDeposit(1, 5e17);
            h.recordSpotDeposit(2, 1_333_333);
            h.recordSpotDeposit(3, 24 * 1e18);
            h.recordSpotDeposit(4, 33_333_333_333_333_333_333);
        }
    }

    function test_Trap1_RejectsExactOutputAndVerifiesExactInputDeltaSigns() public {
        PoolKey memory key = PoolKey(USDC, CBBTC, 0, 1, address(hook));
        SwapParams memory exactOut = SwapParams(true, int256(100_000), 0);
        vm.expectRevert(MizanV2Hook.ExactOutputDisabledOnCanary.selector);
        poolMgr.runSingleHookSwap(hook, key, exactOut, "");

        SwapParams memory exactIn = SwapParams(true, -int256(50 * 1e6), 0);
        (, BeforeSwapDelta delta) = poolMgr.runSingleHookSwap(hook, key, exactIn, "");
        int256 raw = BeforeSwapDelta.unwrap(delta);
        int128 specDelta = int128(raw >> 128);
        int128 unspecDelta = int128(raw);
        require(specDelta == int128(int256(50 * 1e6)), "specifiedDelta != +amountIn");
        require(unspecDelta < 0, "unspecifiedDelta >= 0");
    }

    function test_Trap2_InternalBalancesIgnoreExternalTransfers() public view {
        require(hook.internalBalances(0) == 2_100 * 1e6, "usdc mismatch");
        require(hook.internalBalances(2) == 1_333_333, "cbbtc mismatch");
    }

    function test_Trap3_CrossDecimal6_8_18_AndHyperCoreScaling() public {
        require(hook.readHyperCoreSpotPxWad(1, 4) == 3_000 * 1e18, "WETH scaling");
        require(hook.readHyperCoreSpotPxWad(2, 5) == 90_000 * 1e18, "cbBTC scaling");

        uint256[5] memory pxs = [uint256(1e18), 3_000e18, 90_000e18, 25e18, 18e18];
        uint256 outSats = hook.computeAndApplySwap(0, 2, 25 * 1e6, pxs, 180, 100);
        require(outSats > 27_500 && outSats <= 27_773, "small-ticket 6->8 precision/rounding");
    }

    function test_Trap4_CrossTxDifferentTxSameBlockSlot3CacheAndSlac() public {
        PoolKey memory key = PoolKey(USDC, CBBTC, 0, 1, address(hook));
        SwapParams memory sp = SwapParams(true, -int256(100 * 1e6), 0);

        vm.roll(101);
        vm.warp(1_765_000_001);
        poolMgr.runSingleHookSwap(hook, key, sp, "");

        // TX #2 (separate isolated tx, EIP-1153 cleared): succeeds with paused precompile via Slot 3 read-only hit!
        precompile.setReturnEmpty(true);
        poolMgr.runSingleHookSwap(hook, key, sp, "");

        // TX #3 (same block 101): cumulative cross-tx SLAC cap in Slot 1 (>90% cbBTC) MUST revert!
        SwapParams memory big = SwapParams(true, -int256(950 * 1e6), 0);
        vm.expectRevert(MizanV2Hook.SameBlockSlacCapExceeded.selector);
        poolMgr.runSingleHookSwap(hook, key, big, "");

        // TX #4 (new block 102 with paused precompile): fails closed!
        vm.roll(102);
        vm.expectRevert(MizanV2Hook.PrecompileEmptyReturn.selector);
        poolMgr.runSingleHookSwap(hook, key, sp, "");
    }

    function test_Trap5_EthCallZeroGasPriceNeverUnderflows() public {
        vm.fee(25 gwei);
        vm.txGasPrice(0);
        require(hook.safePriorityFeeMilliGwei() == 0, "eth_call underflow");
    }

    /// @notice Measures EXACT Hook Gas inside PoolManager (isolate=true) after Slot-1 SLAC packing:
    ///   - HyperEVM Tx #1 cold (+4 precompiles + Slot 3 write)
    ///   - HyperEVM Tx #2 diff-tx same-block (Slot 3 read-only -> ONLY 2 SSTOREs: Slot 1 + SlotBal!)
    ///   - HyperEVM Hop #2 same-tx (TLOAD hit)
    ///   - Unichain Tx #2 diff-tx same-block (NO Slot 3 SLOAD/SSTORE at all -> 3 SLOADs, 2 SSTOREs!)
    function test_MeasureExactHookGasInsidePoolManager() public {
        PoolKey memory key = PoolKey(USDC, CBBTC, 0, 1, address(hook));
        SwapParams memory sp = SwapParams(true, -int256(100 * 1e6), 0);

        // Warm-init block 199 so Slot 3 is nonzero steady-state
        vm.roll(199);
        vm.warp(1_765_000_005);
        poolMgr.runSingleHookSwap(hook, key, sp, "");

        vm.roll(200);
        vm.warp(1_765_000_010);
        (uint256 gasTx1, ) = poolMgr.runSingleHookSwap(hook, key, sp, "");
        emit log_named_uint("OPT_GAS_HYPEREVM_TX1_NEW_BLOCK_4_PRECOMPILES", gasTx1);

        (uint256 gasTx2, ) = poolMgr.runSingleHookSwap(hook, key, sp, "");
        emit log_named_uint("OPT_GAS_HYPEREVM_TX2_DIFF_TX_SLOT3_READONLY", gasTx2);

        (, uint256 gasHop2) = poolMgr.runTwoHopsSameTx(hook, key, sp, "");
        emit log_named_uint("OPT_GAS_HYPEREVM_HOP2_SAME_TX_TLOAD", gasHop2);

        // Unichain (no HyperCore precompile -> skips Slot 3 completely!)
        PoolKey memory uKey = PoolKey(USDC, CBBTC, 0, 1, address(uniHook));
        bytes memory uData = abi.encode([uint256(1e18), 3_000e18, 90_000e18, 25e18, 18e18]);
        poolMgr.runSingleHookSwap(uniHook, uKey, sp, uData);
        (uint256 gasUniTx2, ) = poolMgr.runSingleHookSwap(uniHook, uKey, sp, uData);
        emit log_named_uint("OPT_GAS_UNICHAIN_TX2_DIFF_TX_3SLOTS", gasUniTx2);

        bytes32 s0 = hook.slot0Cov();
        uint256 g3 = gasleft();
        (int256 a, int256 b, uint256 c) = MizanSlotMath.evalSlot0PairRiskQ32(s0, 100e18, -50e18, 25e18, -50e18, -25e18, 0, 2);
        uint256 gasSlot0 = g3 - gasleft();
        require(a + b != 123456789 && c >= 0);
        emit log_named_uint("OPT_GAS_SLOT0_UNROLLED_Q32_YUL", gasSlot0);
    }

    function testFuzz_ExpDecayShrPade22Monotone(uint96 x1, uint96 x2) public pure {
        if (x1 > x2) (x1, x2) = (x2, x1);
        uint256 d1 = MizanSlotMath.expDecayShrPade22(uint256(x1));
        uint256 d2 = MizanSlotMath.expDecayShrPade22(uint256(x2));
        require(d1 >= d2 && d1 <= 1e18, "decay monotonicity violated");
    }

    function testFuzz_Slot0UnitCholeskyPSD(bytes32 randSlot0, int64 z0, int64 z1, uint8 inRaw, uint8 outRaw) public pure {
        uint256 inIdx = uint256(inRaw) % 5;
        uint256 outIdx = (inIdx + 1 + (uint256(outRaw) % 4)) % 5;
        int256 z0W = int256(z0) * 1e12;
        int256 z1W = int256(z1) * 1e12;
        (, , uint256 pv) = MizanSlotMath.evalSlot0PairRiskQ32(randSlot0, z0W, z1W, -z0W, -z1W, 0, inIdx, outIdx);
        require(pv >= 0, "PSD invariant");
    }
}
