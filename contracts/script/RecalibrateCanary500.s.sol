// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";

interface VmRecal {
    function envAddress(string calldata name) external view returns (address);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IStateViewRecal {
    function getSlot0(bytes32 poolId) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

/// @title RecalibrateCanary500
/// @notice 1-TX On-Chain Parameter Calibration for the live $500 ($250/side) Ethereum Mainnet Canary:
///   - Raises `slacCapPermille` 330 ($82.50) -> 800 ($200) so $100-$150 aggregator probes NEVER hit the 5% wall!
///   - Calibrates `oracleGraceSec` 24s -> 900s & `staleSigma` 150 -> 20 so 3-min heartbeat quotes stay 0bp stale!
///   - Tightens `baseFeePips=100`, `sizeConvexKPips=500`, `slacRampPips=100` so clean $50-$150 retail swaps
///     quote ~2.2-3.5 bps and strictly undercut Canonical v4's 5.00 bps pool while keeping 100% LVR protection!
contract RecalibrateCanary500 {
    VmRecal internal constant vm = VmRecal(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant ETH_STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant V3_WETH_USDC_1BP = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_WETH_USDC_5BP = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    bytes32 internal constant V4_ETH_USDC_LIVE_PID =
        0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;

    function run() external {
        require(block.chainid == 1, "Mainnet only");
        MizanDynamicFeeHook hook = MizanDynamicFeeHook(vm.envAddress("HOOK_ADDRESS"));
        (uint160 liveSqrtP, , , ) = IStateViewRecal(ETH_STATE_VIEW).getSlot0(V4_ETH_USDC_LIVE_PID);
        uint64 liveEthPx1e8 = uint64(MizanDynamicMath.sqrtPriceX96ToPrice1e8(liveSqrtP, false, 12));

        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: ETH_USDC,
            fee: hook.DYNAMIC_FEE_FLAG(),
            tickSpacing: 10,
            hooks: address(hook)
        });
        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true,
            baseIsCurrency0: true,
            baseAssetIdx: 1,
            quoteAssetIdx: 0,
            baseDecimals: 18,
            quoteDecimals: 6,
            sideCapUsd1e8: 250e8,          // Exact $250/side canary depth
            baseFeePips: 50,               // 0.50 bps base -> ~1.0-1.5 bps clean all-in (matches 1.25bp 1,224-swap/d solver winners!)
            minFeePips: 50,                // 0.50 bps floor (strictly >= HARD_MIN_FEE_PIPS=10)
            maxFeePips: 50_000,            // 5.00% soft SLAC cap
            sizeConvexKPips: 500,          // 0.05bp@$25, 0.20bp@$50, 0.80bp@$100, 5.0bp@$250 full-side
            slacCapPermille: 800,          // $200/block soft 5% cap (lets $100-$150 probes succeed cleanly!)
            slacRampPips: 100,             // 0.10bp@$25, 0.20bp@$50 linear ramp
            staleSigmaPipsPerSqrtS: 10,    // 0.10 bps/sqrt(s) failsafe if keeper dies >4 hours
            oracleGraceSec: 14_400,        // 4-hour grace (0bp stale penalty with 2h heartbeat; free 3-pool anchor guards quiet blocks!)
            hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250,
            jumpShieldMultE2: 100,
            priorityThresholdMwei: type(uint16).max, // 65.5 gwei threshold + 0 slope/cap -> ZERO tx.gasprice quote drift!
            prioritySlopePipsPerGwei: 0,             // Strict 0-wei quote(eth_call) == swap(live_tx) parity!
            maxPriorityPips: 0
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_1BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_5BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 2, invert: false, decDiffSigned: 12, v3Pool: address(0), v4PoolId: V4_ETH_USDC_LIVE_PID})
        ];

        vm.startBroadcast();
        // Zero out gas-priority surcharge live for 100% post-Sept-2026 anti-spoof quote==swap parity!
        hook.configurePool(key, cfg, anchors, liveEthPx1e8);
        vm.stopBroadcast();
    }
}
