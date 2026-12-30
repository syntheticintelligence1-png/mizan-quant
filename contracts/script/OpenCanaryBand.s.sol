// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";

interface VmOpen {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IERC20Open {
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @title OpenCanaryBand
/// @notice 1-Click Zero-Manual-Math Liquidity Seeder for BOTH Stage 0 (Sepolia) and Stage 1 ($500 Mainnet Canary).
/// @dev Reads live `sqrtPriceX96` & `currentTick` from `MizanBandManager.getKeeperSnapshot()`, computes exact
///      Q96 liquidity `L` with a 99.5% safety haircut from your `DEPOSIT_ETH_WEI` + `DEPOSIT_USDC_1E6`,
///      deposits both into `MizanBandManager`, and opens the `+/-80`-tick band with a `+/-15`-tick slippage guard!
///
/// Usage ($500 Mainnet Canary = 0.172 ETH + 250 USDC, or Sepolia fake money):
///   BAND_MANAGER_ADDRESS=0x... DEPOSIT_ETH_WEI=172000000000000000 DEPOSIT_USDC_1E6=250000000 \
///   forge script contracts/script/OpenCanaryBand.s.sol:OpenCanaryBand --rpc-url "$PRIMARY_RPC" --broadcast --interactive -vvv
contract OpenCanaryBand {
    VmOpen internal constant vm = VmOpen(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant Q96 = 1 << 96;

    event CanaryBandOpened(
        address indexed manager,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 ethDeposited,
        uint256 usdcDeposited
    );

    /// @notice Exact Uniswap v3/v4 TickMath `getSqrtRatioAtTick(int24)` (no external deps).
    function getSqrtRatioAtTick(int24 tick) public pure returns (uint160 sqrtPriceX96) {
        uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
        require(absTick <= 887272, "TICK_OUT_OF_RANGE");

        uint256 ratio = absTick & 0x1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
        if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
        if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;

        if (tick > 0) ratio = type(uint256).max / ratio;
        sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
    }

    function _floorToSpacing(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && (tick % spacing) != 0) compressed -= 1;
        return compressed * spacing;
    }

    /// @notice Exact Uniswap v4 liquidity `L` from `(amount0, amount1)` at `sqrtP` across `[sqrtA, sqrtB]` with 99.5% haircut.
    function computeSafeLiquidity995(
        uint160 sqrtP,
        uint160 sqrtA,
        uint160 sqrtB,
        uint256 amount0,
        uint256 amount1
    ) public pure returns (uint128) {
        require(sqrtA < sqrtB && sqrtP > sqrtA && sqrtP < sqrtB, "price must lie inside 2-sided band");
        // L0 = amount0 * (sqrtP * sqrtB / Q96) / (sqrtB - sqrtP)
        uint256 inter = MizanDynamicMath.mulDivSafe(uint256(sqrtP), uint256(sqrtB), Q96);
        uint256 l0 = MizanDynamicMath.mulDivSafe(amount0, inter, uint256(sqrtB) - uint256(sqrtP));
        // L1 = amount1 * Q96 / (sqrtP - sqrtA)
        uint256 l1 = MizanDynamicMath.mulDivSafe(amount1, Q96, uint256(sqrtP) - uint256(sqrtA));
        uint256 lMin = l0 < l1 ? l0 : l1;
        uint256 lSafe = (lMin * 9950) / 10_000; // 99.5% haircut absorbs 1-wei / sub-tick drift cleanly!
        require(lSafe > 0 && lSafe <= type(uint128).max, "invalid computed L");
        return uint128(lSafe);
    }

    function run() external returns (int24 tLo, int24 tHi, uint128 liq) {
        address mgrAddr = vm.envAddress("BAND_MANAGER_ADDRESS");
        require(mgrAddr != address(0), "set BAND_MANAGER_ADDRESS");
        MizanBandManager manager = MizanBandManager(payable(mgrAddr));

        uint256 ethDeposit = vm.envUint("DEPOSIT_ETH_WEI");     // e.g. 172000000000000000 (~$250 ETH)
        uint256 usdcDeposit = vm.envUint("DEPOSIT_USDC_1E6");   // e.g. 250000000 ($250 USDC)
        require(ethDeposit > 0 && usdcDeposit > 0, "set DEPOSIT_ETH_WEI and DEPOSIT_USDC_1E6");

        int24 halfWidth = 80;
        try vm.envUint("HALF_WIDTH_TICKS") returns (uint256 hw) {
            if (hw >= 10 && hw <= 600 && (hw % 10) == 0) halfWidth = int24(int256(hw));
        } catch {}

        (, address currency1, , int24 tickSpacing, ) = manager.poolKey();
        (, , , int24 curTick, uint160 curSqrtP, uint256 idleEth, uint256 idleUsdc, , ) = manager.getKeeperSnapshot();
        require(curSqrtP > 0, "pool not initialized");

        int24 center = _floorToSpacing(curTick, tickSpacing);
        tLo = center - halfWidth;
        tHi = center + halfWidth;
        uint160 sqrtA = getSqrtRatioAtTick(tLo);
        uint160 sqrtB = getSqrtRatioAtTick(tHi);

        liq = computeSafeLiquidity995(curSqrtP, sqrtA, sqrtB, idleEth + ethDeposit, idleUsdc + usdcDeposit);

        vm.startBroadcast();
        (bool okEth, ) = payable(address(manager)).call{value: ethDeposit}("");
        require(okEth, "ETH deposit failed");
        require(IERC20Open(currency1).approve(address(manager), usdcDeposit), "USDC approve failed");
        manager.depositERC20(currency1, usdcDeposit);
        manager.recenterBand(tLo, tHi, liq, 0, curTick - 15, curTick + 15);
        vm.stopBroadcast();

        emit CanaryBandOpened(address(manager), tLo, tHi, liq, ethDeposit, usdcDeposit);
    }
}
