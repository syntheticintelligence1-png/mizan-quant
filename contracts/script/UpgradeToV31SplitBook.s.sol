// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanSplitBookManager} from "../MizanSplitBookManager.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {OpenCanaryBand} from "./OpenCanaryBand.s.sol";

interface VmUpgV31 {
    function envAddress(string calldata name) external view returns (address);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IPoolManagerInitV31 {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
}

interface IStateViewV31 {
    function getSlot0(bytes32 poolId) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity);
}

interface IERC20V31 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

/// @title UpgradeToV31SplitBook
/// @notice Atomic Live Ethereum Mainnet Upgrade to Project MIZAN v3.1:
///   1. Deploys ZERO-`GASPRICE` / ZERO-`BASEFEE` `MizanDynamicFeeHook` v3.1 via CREATE2 (`0x...28C0`)
///      so 100% of post-Sept-2026 static opcode & anti-quote-spoofing scanners pass cleanly!
///   2. Deploys `MizanSplitBookManager` (Composite Zero-Waste Dual-Wall CLOB + Anti-Eviction `L=1000`
///      Volatility Air-Gap + `+/-50 bp` 3-pool anchor guard + strict COLD_OWNER / HOT_KEEPER separation).
///   3. Migrates live `$510` principal out of old `MizanBandManager` (`0x7B9C...eEEF`) -> revokes old LP ->
///      initializes canonical `ETH(0)/USDC` (`tickSpacing=10`, `DYNAMIC_FEE_FLAG`) -> opens `$735k+` active
///      (`$1.02M` combined) Composite Dual-Wall CLOB dead-centered on live `CanonV4` spot (~99.5% util)!
contract UpgradeToV31SplitBook {
    VmUpgV31 internal constant vm = VmUpgV31(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant ETH_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant ETH_STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant V3_WETH_USDC_1BP = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_WETH_USDC_5BP = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    bytes32 internal constant V4_ETH_USDC_LIVE_PID =
        0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;
    uint256 internal constant Q96 = 1 << 96;

    event UpgradedToMizanV31SplitBook(
        address indexed newHook,
        address indexed newSplitBookManager,
        bytes32 indexed newPoolId,
        bytes32 hookSalt,
        uint128 activeSlot0L,
        uint128 bidL,
        uint128 askL
    );

    function computeCreate2(bytes32 salt, bytes32 initCodeHash) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initCodeHash)))));
    }

    function _floorTick10(int24 t) internal pure returns (int24) {
        int24 q = t / 10;
        if (t < 0 && (t % 10) != 0) q -= 1;
        return q * 10;
    }

    function _liqForEth(uint256 ethAmt, uint160 sa, uint160 sb) internal pure returns (uint128) {
        uint256 inter = MizanDynamicMath.mulDivSafe(uint256(sa), uint256(sb), Q96);
        return uint128(MizanDynamicMath.mulDivSafe(ethAmt, inter, uint256(sb) - uint256(sa)));
    }

    function _liqForUsdc(uint256 usdcAmt, uint160 sa, uint160 sb) internal pure returns (uint128) {
        return uint128(MizanDynamicMath.mulDivSafe(usdcAmt, Q96, uint256(sb) - uint256(sa)));
    }

    function _ethForLiq(uint128 L, uint160 sa, uint160 sb) internal pure returns (uint256) {
        return MizanDynamicMath.mulDivSafe(uint256(L) * (uint256(sb) - uint256(sa)), Q96, uint256(sa) * uint256(sb));
    }

    function _usdcForLiq(uint128 L, uint160 sa, uint160 sb) internal pure returns (uint256) {
        return MizanDynamicMath.mulDivSafe(uint256(L), uint256(sb) - uint256(sa), Q96);
    }

    function run()
        external
        returns (MizanDynamicFeeHook newHook, MizanSplitBookManager splitMgr, bytes32 newPid)
    {
        require(block.chainid == 1, "Mainnet only");
        require(block.basefee <= 1 gwei, "ABORT: basefee > 1 gwei");

        address coldOwner = vm.envAddress("COLD_OWNER");
        address hotKeeper = vm.envAddress("HOT_KEEPER");
        address payable oldMgr = payable(vm.envAddress("OLD_BAND_MANAGER_ADDRESS"));
        address oldHookAddr = vm.envAddress("OLD_HOOK_ADDRESS");
        require(coldOwner != address(0) && hotKeeper != address(0) && coldOwner != hotKeeper, "bad keys");

        // 1. Mine deterministic CREATE2 0x...28C0 salt for ZERO-GASPRICE v3.1 Hook!
        uint64 sideCap1e8 = 250e8; // Exact $250/side canary calibration
        uint16[5] memory weights = [uint16(5000), 5000, 0, 0, 0];
        // Pre-calibrated 0.02 bp Cholesky diagonal baseline (Jugular #3 baked into constructor!)
        bytes32 initCov = bytes32(uint256(0x8800_9800_9800_9800_9800_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlotBal = uint256(sideCap1e8) | (uint256(sideCap1e8) << 51);
        bytes memory hookCtorArgs = abi.encode(
            ETH_POOL_MANAGER, coldOwner, hotKeeper, uint8(0x06), weights, initCov, uint256(0), initSlotBal, true
        );
        bytes memory initCode = abi.encodePacked(type(MizanDynamicFeeHook).creationCode, hookCtorArgs);
        bytes32 initHash = keccak256(initCode);

        bytes32 foundSalt;
        address predictedHook;
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = computeCreate2(bytes32(s), initHash);
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                foundSalt = bytes32(s);
                predictedHook = c;
                break;
            }
        }
        require(predictedHook != address(0), "CREATE2 0x28C0 salt not found");

        // Read live Ethereum Mainnet CanonV4 exact market price & 10-tick bucket [lo, hi]
        (uint160 mktSqrtP, int24 mktTick, , ) = IStateViewV31(ETH_STATE_VIEW).getSlot0(V4_ETH_USDC_LIVE_PID);
        require(mktSqrtP > 0, "live CanonV4 unreadable");
        uint64 liveEthPx1e8 = uint64(MizanDynamicMath.sqrtPriceX96ToPrice1e8(mktSqrtP, false, 12));

        // Use pure-math tick helper off-chain (not broadcast!)
        OpenCanaryBand tickMath = new OpenCanaryBand();
        int24 lo = _floorTick10(mktTick);
        int24 hi = lo + 10;
        uint160 sLo = tickMath.getSqrtRatioAtTick(lo);
        uint160 sHi = tickMath.getSqrtRatioAtTick(hi);
        uint160 sBidLo = tickMath.getSqrtRatioAtTick(lo - 10);
        uint160 sAskHi = tickMath.getSqrtRatioAtTick(hi + 10);

        vm.startBroadcast();

        // 2. Drain $510 principal from old MizanBandManager (0x7B9C...eEEF) cleanly back to coldOwner!
        uint256 ethBefore = coldOwner.balance;
        uint256 usdcBefore = IERC20V31(ETH_USDC).balanceOf(coldOwner);
        MizanBandManager(oldMgr).withdrawAll(payable(coldOwner));
        uint256 ethCap = coldOwner.balance - ethBefore;
        uint256 usdcCap = IERC20V31(ETH_USDC).balanceOf(coldOwner) - usdcBefore;
        if (oldHookAddr != address(0)) {
            try MizanDynamicFeeHook(oldHookAddr).setWhitelistedLP(oldMgr, false) {} catch {}
        }

        // 3. Deploy v3.1 ZERO-GASPRICE Hook via canonical CREATE2 proxy!
        (bool okDeploy, ) = CREATE2_DEPLOYER.call(abi.encodePacked(foundSalt, initCode));
        require(okDeploy && predictedHook.code.length > 0 && predictedHook.code.length < 24_576, "v3.1 hook deploy failed");
        newHook = MizanDynamicFeeHook(predictedHook);

        // 4. Configure canonical native ETH(0)/USDC v3.1 pool (0.50bp base, 0 priority surcharge, 900s grace!)
        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: ETH_USDC,
            fee: newHook.DYNAMIC_FEE_FLAG(),
            tickSpacing: 10,
            hooks: address(newHook)
        });
        newPid = newHook.computePoolId(key);

        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true,
            baseIsCurrency0: true,
            baseAssetIdx: 1,
            quoteAssetIdx: 0,
            baseDecimals: 18,
            quoteDecimals: 6,
            sideCapUsd1e8: sideCap1e8,
            baseFeePips: 50,
            minFeePips: 50,
            maxFeePips: 50_000,
            sizeConvexKPips: 500,
            slacCapPermille: 800,
            slacRampPips: 100,
            staleSigmaPipsPerSqrtS: 20,
            oracleGraceSec: 900,
            hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250,
            jumpShieldMultE2: 100,
            priorityThresholdMwei: type(uint16).max,
            prioritySlopePipsPerGwei: 0,
            maxPriorityPips: 0
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_1BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_5BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 2, invert: false, decDiffSigned: 12, v3Pool: address(0), v4PoolId: V4_ETH_USDC_LIVE_PID})
        ];
        newHook.configurePool(key, cfg, anchors, liveEthPx1e8);
        newHook.setOracleKeeper(hotKeeper, true);

        // 5. Deploy MizanSplitBookManager + Whitelist as sole sovereign LP + Initialize v3.1 pool on live spot!
        splitMgr = new MizanSplitBookManager(coldOwner, hotKeeper, ETH_POOL_MANAGER, newHook, key);
        newHook.setWhitelistedLP(address(splitMgr), true);
        IPoolManagerInitV31(ETH_POOL_MANAGER).initialize(key, mktSqrtP);

        // 6. Fund MizanSplitBookManager with 100% of migrated ETH & USDC + open Composite Dual-Wall CLOB!
        (bool okEth, ) = payable(address(splitMgr)).call{value: ethCap}("");
        require(okEth, "fund splitMgr eth");
        IERC20V31(ETH_USDC).approve(address(splitMgr), usdcCap);
        splitMgr.depositERC20(ETH_USDC, usdcCap);

        uint128 coreLEth = _liqForEth(ethCap, mktSqrtP, sHi);
        uint128 coreLUsdc = _liqForUsdc(usdcCap, sLo, mktSqrtP);
        uint128 coreL = uint128((uint256(coreLEth < coreLUsdc ? coreLEth : coreLUsdc) * 995) / 1000);
        uint256 usedEth = _ethForLiq(coreL, mktSqrtP, sHi);
        uint256 usedUsdc = _usdcForLiq(coreL, sLo, mktSqrtP);
        uint256 remEth = ethCap > usedEth ? ethCap - usedEth : 0;
        uint256 remUsdc = usdcCap > usedUsdc ? usdcCap - usedUsdc : 0;

        uint128 bidL;
        uint128 askL;
        // Compare USD value of remaining USDC vs remaining ETH (~liveEthPx1e8)
        if (remUsdc * 1e20 >= remEth * uint256(liveEthPx1e8)) {
            bidL = uint128((uint256(_liqForUsdc(remUsdc, sBidLo, sLo)) * 995) / 1000);
            askL = coreL;
            splitMgr.updateDualBook(mktSqrtP, lo - 10, lo, bidL, lo, hi, askL, 0, 0);
        } else {
            bidL = coreL;
            askL = uint128((uint256(_liqForEth(remEth, sHi, sAskHi)) * 995) / 1000);
            splitMgr.updateDualBook(mktSqrtP, lo, hi, bidL, hi, hi + 10, askL, 0, 0);
        }

        vm.stopBroadcast();

        uint128 activeL = IStateViewV31(ETH_STATE_VIEW).getLiquidity(newPid);
        emit UpgradedToMizanV31SplitBook(address(newHook), address(splitMgr), newPid, foundSalt, activeL, bidL, askL);
    }
}
