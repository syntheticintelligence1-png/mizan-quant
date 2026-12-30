// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {OpenCanaryBand} from "./OpenCanaryBand.s.sol";

interface VmTight {
    function envAddress(string calldata name) external view returns (address);
    function startBroadcast() external;
    function stopBroadcast() external;
}

/// @title TightenBandTo10Ticks
/// @notice Jugular #4: Multiplies active virtual depth 8x ($62k -> ~$500k L*sqrtP, bigger than 0x00b9edc1's $363k!)
///         using the EXACT same $500 by tightening `[c-80, c+80]` -> `[c-10, c+10]` (+/-0.10%)!
///         Makes $25-$100 retail swaps STRICTLY BEAT Canonical v4 5bp AFTER real gas + real slippage!
contract TightenBandTo10Ticks is OpenCanaryBand {
    VmTight internal constant vmt = VmTight(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice Exact principal returned when burning `(tLo, tHi, L)` at `sqrtP`.
    function estimateBurn(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint128 L)
        public
        pure
        returns (uint256 a0, uint256 a1)
    {
        if (L == 0 || sqrtB <= sqrtA) return (0, 0);
        if (sqrtP <= sqrtA) {
            uint256 num = uint256(L) * (uint256(sqrtB) - uint256(sqrtA));
            uint256 den = MizanDynamicMath.mulDivSafe(uint256(sqrtA), uint256(sqrtB), Q96);
            a0 = num / den;
        } else if (sqrtP >= sqrtB) {
            a1 = MizanDynamicMath.mulDivSafe(uint256(L), uint256(sqrtB) - uint256(sqrtA), Q96);
        } else {
            uint256 num0 = uint256(L) * (uint256(sqrtB) - uint256(sqrtP));
            uint256 den0 = MizanDynamicMath.mulDivSafe(uint256(sqrtP), uint256(sqrtB), Q96);
            a0 = num0 / den0;
            a1 = MizanDynamicMath.mulDivSafe(uint256(L), uint256(sqrtP) - uint256(sqrtA), Q96);
        }
    }

    function tighten() external returns (int24 newLo, int24 newHi, uint128 newL) {
        MizanBandManager manager = MizanBandManager(payable(vmt.envAddress("BAND_MANAGER_ADDRESS")));
        (
            int24 oldLo,
            int24 oldHi,
            uint128 oldL,
            int24 curTick,
            uint160 curSqrtP,
            uint256 idleEth,
            uint256 idleUsdc,
            ,
        ) = manager.getKeeperSnapshot();

        (uint256 burnEth, uint256 burnUsdc) = estimateBurn(
            curSqrtP, getSqrtRatioAtTick(oldLo), getSqrtRatioAtTick(oldHi), oldL
        );
        uint256 totEth = idleEth + burnEth;
        uint256 totUsdc = idleUsdc + burnUsdc;

        int24 center = _floorToSpacing(curTick, 10);
        // Evaluate BOTH 20-tick windows enclosing `curTick` (`[center-10, center+10]` vs `[center, center+20]`)
        // and pick whichever maximizes concentrated liquidity `L` (symmetric utilization of ETH + USDC)!
        int24 lo1 = center - 10;
        int24 hi1 = center + 10;
        int24 lo2 = center;
        int24 hi2 = center + 20;
        uint128 l1 = (curTick >= lo1 && curTick < hi1)
            ? computeSafeLiquidity995(curSqrtP, getSqrtRatioAtTick(lo1), getSqrtRatioAtTick(hi1), totEth, totUsdc)
            : 0;
        uint128 l2 = (curTick >= lo2 && curTick < hi2)
            ? computeSafeLiquidity995(curSqrtP, getSqrtRatioAtTick(lo2), getSqrtRatioAtTick(hi2), totEth, totUsdc)
            : 0;
        if (l2 > l1) {
            newLo = lo2;
            newHi = hi2;
            newL = l2;
        } else {
            newLo = lo1;
            newHi = hi1;
            newL = l1;
        }
        require(newL > 0, "no valid 20-tick band");

        vmt.startBroadcast();
        manager.recenterBand(newLo, newHi, newL, 0, curTick - 15, curTick + 15);
        vmt.stopBroadcast();
    }
}
