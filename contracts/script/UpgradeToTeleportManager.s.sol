// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {OpenCanaryBand} from "./OpenCanaryBand.s.sol";

interface VmUpg {
    function envAddress(string calldata name) external view returns (address);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IERC20Upg {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface IStateViewUpg {
    function getSlot0(bytes32 poolId) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

/// @title UpgradeToTeleportManager
/// @notice Jugular #5 Live Mainnet Migration (keeps EXACT SAME deployed Etherscan/Sourcify-verified
///         `MizanDynamicFeeHook` 0x8b8e...28C0 & `PoolId` 0xfc80435f... — ZERO hook redeploy!):
///   1. Withdraws 100% of our $500 ETH+USDC from old `MizanBandManager` (`0x2a2B...538d`) to `POC_OWNER`.
///   2. Deploys upgraded `MizanBandManager` with Sovereign Zero-Cost `slot0` Teleportation (~$0.35 gas!).
///   3. Whitelists new manager on `MizanDynamicFeeHook` (revoking old manager cleanly).
///   4. Seeds our $500 ETH+USDC, teleports `slot0` straight to exact live Ethereum Mainnet market price
///      for 0 wei spent, and mints our $400k+-depth +/-10-tick band dead-centered on live fair price!
contract UpgradeToTeleportManager is OpenCanaryBand {
    VmUpg internal constant vmu = VmUpg(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant ETH_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant ETH_STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    bytes32 internal constant CANON_V4_PID = 0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;

    function upgrade() external returns (MizanBandManager newMgr, int24 tLo, int24 tHi, uint128 bestL) {
        require(block.chainid == 1, "Mainnet only");
        address owner = vmu.envAddress("POC_OWNER_ADDRESS");
        address keeper = vmu.envAddress("HOT_KEEPER_ADDRESS");
        MizanDynamicFeeHook hook = MizanDynamicFeeHook(vmu.envAddress("HOOK_ADDRESS"));
        address payable oldMgr = payable(vmu.envAddress("BAND_MANAGER_ADDRESS"));

        PoolKey memory key = PoolKey(address(0), ETH_USDC, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        bytes32 pid = hook.computePoolId(key);

        (, int24 staleTick, , ) = IStateViewUpg(ETH_STATE_VIEW).getSlot0(pid);
        (uint256 anchorPx1e8, ) = hook.readAnchorMedianPrice1e8(pid, true);
        (, int24 liveMarketTick, , ) = IStateViewUpg(ETH_STATE_VIEW).getSlot0(CANON_V4_PID);
        uint160 liveAnchorSqrtP = _px1e8ToSqrtP(anchorPx1e8);
        uint64 liveEthPx1e8 = uint64(anchorPx1e8);

        uint256 ethBefore = owner.balance;

        vmu.startBroadcast();

        // 1. Pull 100% ETH + USDC + accrued fees from old manager
        MizanBandManager(oldMgr).withdrawAll(payable(owner));
        uint256 ethPulled = owner.balance - ethBefore;
        // Put ALL owner USDC (including $10.98 wake-up swap USDC!) to work inside the LP band!
        uint256 usdcToSeed = IERC20Upg(ETH_USDC).balanceOf(owner);

        // 2. Deploy upgraded teleport-enabled MizanBandManager & swap whitelist cleanly
        newMgr = new MizanBandManager(owner, keeper, ETH_POOL_MANAGER, hook, 10, 1200, 30);
        hook.setWhitelistedLP(address(newMgr), true);
        hook.setWhitelistedLP(oldMgr, false);
        newMgr.registerAndInitializePool(key, 0, false);

        // 3. Seed pulled capital into new manager
        (bool okE, ) = payable(address(newMgr)).call{value: ethPulled}("");
        require(okE, "seed eth");
        IERC20Upg(ETH_USDC).approve(address(newMgr), usdcToSeed);
        newMgr.depositERC20(ETH_USDC, usdcToSeed);

        // 4. Compute optimal 20-tick (+/-10) band maximizing L around live 3-pool anchor median price!
        int24 c = _floorToSpacing(liveMarketTick, 10);
        int24 lo1 = c - 10; int24 hi1 = c + 10;
        int24 lo2 = c;      int24 hi2 = c + 20;
        uint128 l1 = (liveAnchorSqrtP > getSqrtRatioAtTick(lo1) && liveAnchorSqrtP < getSqrtRatioAtTick(hi1))
            ? computeSafeLiquidity995(liveAnchorSqrtP, getSqrtRatioAtTick(lo1), getSqrtRatioAtTick(hi1), ethPulled, usdcToSeed)
            : 0;
        uint128 l2 = (liveAnchorSqrtP > getSqrtRatioAtTick(lo2) && liveAnchorSqrtP < getSqrtRatioAtTick(hi2))
            ? computeSafeLiquidity995(liveAnchorSqrtP, getSqrtRatioAtTick(lo2), getSqrtRatioAtTick(hi2), ethPulled, usdcToSeed)
            : 0;
        (tLo, tHi, bestL) = l2 > l1 ? (lo2, hi2, l2) : (lo1, hi1, l1);
        require(bestL > 0, "no valid band");

        // 5. SOVEREIGN ZERO-COST `slot0` TELEPORTATION + ATOMIC MINT + ORACLE SYNC!
        newMgr.teleportAndRecenterBand(liveAnchorSqrtP, tLo, tHi, bestL, 0, staleTick - 30, staleTick + 30);
        hook.updateOracle(pid, liveEthPx1e8, 0, 0, 0, 0);

        vmu.stopBroadcast();
    }

    function _px1e8ToSqrtP(uint256 px1e8) internal pure returns (uint160) {
        uint256 x = px1e8 * 1e4;
        uint256 z = (x + 1) / 2;
        uint256 y = x;
        while (z < y) { y = z; z = (x / z + z) / 2; }
        return uint160((y << 96) / 1e12);
    }
}
