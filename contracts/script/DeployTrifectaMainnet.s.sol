// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanPhantomOmnibusHook, IPoolManagerPhantom} from "../MizanPhantomOmnibusHook.sol";
import {MizanHookFactory} from "../MizanHookFactory.sol";
import {OpenCanaryBand} from "./OpenCanaryBand.s.sol";

interface VmDeployAll {
    function envUint(string calldata) external view returns (uint256);
    function envAddress(string calldata) external view returns (address);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
    function getNonce(address account) external view returns (uint64);
    function computeCreateAddress(address deployer, uint256 nonce) external pure returns (address);
}

interface IV3Slot0All {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
    function token0() external view returns (address);
}

interface IERC20DeployAll {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IStateViewAll {
    function getLiquidity(bytes32 poolId) external view returns (uint128);
}

/// @title DeployTrifectaMainnet
/// @notice Production Ethereum Mainnet deployment script for the complete MIZAN Singularity Stack:
///   1. **Breakthrough #1 (`MizanPhantomOmnibusHook` at CREATE2 `0x...28C0`)**:
///      - Funded with shared pure-spot ERC-6909 omnibus claims (`0.005 ETH` + available `POC_OWNER` USDC)
///      - Registers & seeds 5 live Mainnet pools sharing that ONE omnibus simultaneously:
///        `ETH/USDC`, `ETH/LINK`, `ETH/AAVE`, `ETH/PAXG`, `ETH/UNI` (all `L == 1,000` anti-eviction dust!)
///   2. **Breakthrough #3 (`MizanHookFactory` + Multi-Tenant `MizanDynamicFeeHook` at CREATE2 `0x...28C0`)**:
///      - Permissionless 1-click Zero-LVR / 0%-Uniswap-Tax Split-Book SaaS Launcher
///      - Immutable `10.0%` (`1000 bps`) `Ujrah` software licensing stream -> `PROTOCOL_TREASURY` (`0x404dD2db...`)
///      - Strict multi-tenant per-pool keeper isolation (`poolToKeeper[pid]`)
///   - ZERO disruption to existing live `$510` v3.1 canary (`0x0a23...e8C0` / `0x281c...0e8b`)!
contract DeployTrifectaMainnet {
    VmDeployAll internal constant vm = VmDeployAll(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant SV = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant PROTOCOL_TREASURY = 0x404dD2db07898c59a141C2454d03F505Ede64878;

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant LINK = 0x514910771AF9Ca656af840dff83E8264EcF986CA;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant PAXG = 0x45804880De22913dAFE09f4980848ECE6EcbAf78;
    address internal constant UNI  = 0x1f9840a85d5aF5bf1D1762F925BDADdC4201F984;

    // Canonical live Ethereum Mainnet Uniswap V3 spot reference pools (100% Halal — ZERO AAVE!)
    address internal constant V3_USDC_WETH_1BP  = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_LINK_WETH_30BP = 0xa6Cc3C2531FdaA6Ae1A3CA84c2855806728693e8;
    address internal constant V3_WBTC_WETH_5BP  = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;
    address internal constant V3_PAXG_WETH_30BP = 0x8A7e585048bdA875e64024118c506B14f78166dd;
    address internal constant V3_UNI_WETH_30BP  = 0x1d42064Fc4Beb5F8aAF85F4617AE8b3b5B8Bd801;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;

    event log_named_address(string key, address val);
    event log_named_bytes32(string key, bytes32 val);
    event log_named_uint(string key, uint256 val);

    function _floorTick10(int24 t) internal pure returns (int24) {
        int24 q = t / 10;
        if (t < 0 && (t % 10) != 0) q -= 1;
        return q * 10;
    }

    function _liveV3SqrtPAndTickEth0(address v3Pool) internal view returns (uint160 spEth0, int24 tkEth0) {
        (uint160 sp, int24 tk, , , , , ) = IV3Slot0All(v3Pool).slot0();
        if (IV3Slot0All(v3Pool).token0() == WETH) {
            return (sp, tk);
        }
        return (uint160((uint256(1) << 192) / uint256(sp)), -tk);
    }

    function _mineSalt(bytes memory initCode) internal pure returns (bytes32 salt, address predicted) {
        bytes32 initHash = keccak256(initCode);
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, bytes32(s), initHash)))));
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                return (bytes32(s), c);
            }
        }
        revert("salt not found");
    }

    function run() external {
        uint256 ownerPk = vm.envUint("POC_OWNER_PRIVATE_KEY");
        address owner = vm.envAddress("POC_OWNER_ADDRESS");
        address keeper = vm.envAddress("HOT_KEEPER_ADDRESS");

        // 1. Read exact live V3 Mainnet spot prices BEFORE broadcast
        (uint160 spUsdc, ) = _liveV3SqrtPAndTickEth0(V3_USDC_WETH_1BP);
        (, int24 tkLink) = _liveV3SqrtPAndTickEth0(V3_LINK_WETH_30BP);
        (, int24 tkWbtc) = _liveV3SqrtPAndTickEth0(V3_WBTC_WETH_5BP);
        (, int24 tkPaxg) = _liveV3SqrtPAndTickEth0(V3_PAXG_WETH_30BP);
        (, int24 tkUni)  = _liveV3SqrtPAndTickEth0(V3_UNI_WETH_30BP);

        OpenCanaryBand tickMath = new OpenCanaryBand();
        uint160 spLink = tickMath.getSqrtRatioAtTick(_floorTick10(tkLink));
        uint160 spWbtc = tickMath.getSqrtRatioAtTick(_floorTick10(tkWbtc));
        uint160 spPaxg = tickMath.getSqrtRatioAtTick(_floorTick10(tkPaxg));
        uint160 spUni  = tickMath.getSqrtRatioAtTick(_floorTick10(tkUni));

        // 2. Prepare CREATE2 initCode for Phantom Omnibus Hook (`0x...28C0`)
        bytes memory phantomInit = abi.encodePacked(
            type(MizanPhantomOmnibusHook).creationCode,
            abi.encode(PM, owner, keeper)
        );
        (bytes32 phantomSalt, address phantomAddr) = _mineSalt(phantomInit);

        // 3. Predict EXACT nonce for `MizanHookFactory` deployment by `owner`!
        // Count EXACT broadcast txs from `owner` BEFORE `new MizanHookFactory(...)`:
        //   tx +0: CREATE2 deploy `MizanPhantomOmnibusHook`
        //   tx +1: `phantom.depositOmnibus{value: 0.004 ether}(address(0), 0.004 ether)`
        //   tx +2 (if usdcBal > 0): `USDC.approve(phantom, usdcBal)`
        //   tx +3 (if usdcBal > 0): `phantom.depositOmnibus(USDC, usdcBal)`
        //   tx +4..+8: 5x `phantom.registerAndSeedPool(...)` (ETH/USDC, ETH/LINK, ETH/AAVE, ETH/PAXG, ETH/UNI)
        //   tx +9: CREATE2 deploy multi-tenant `MizanDynamicFeeHook` (`OWNER = expectedFactory`)
        //   tx +10: `new MizanHookFactory(...)`  <-- EXACT NONCE!
        uint256 usdcBal = IERC20DeployAll(USDC).balanceOf(owner);
        uint256 seedUsdc = usdcBal > 1e6 ? (usdcBal - 1e6) : 0; // keep $1 USDC in owner for optional tests
        uint256 txsBeforeFactory = 1 + 1 + (seedUsdc > 0 ? 2 : 0) + 5 + 1;
        uint64 startNonce = vm.getNonce(owner);
        address expectedFactory = vm.computeCreateAddress(owner, uint256(startNonce) + txsBeforeFactory);

        uint16[5] memory weights = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x8800_9800_9800_9800_9800_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlotBal = uint256(500_000e8) | (uint256(500_000e8) << 51);
        bytes memory sharedHookInit = abi.encodePacked(
            type(MizanDynamicFeeHook).creationCode,
            abi.encode(PM, expectedFactory, keeper, uint8(0x06), weights, initCov, uint256(0), initSlotBal, true)
        );
        (bytes32 sharedHookSalt, address sharedHookAddr) = _mineSalt(sharedHookInit);

        emit log_named_address("PREDICTED_PHANTOM_OMNIBUS_HOOK", phantomAddr);
        emit log_named_bytes32("PHANTOM_SALT", phantomSalt);
        emit log_named_address("PREDICTED_FACTORY_SHARED_HOOK", sharedHookAddr);
        emit log_named_bytes32("SHARED_HOOK_SALT", sharedHookSalt);
        emit log_named_address("PREDICTED_MIZAN_HOOK_FACTORY", expectedFactory);
        emit log_named_uint("SEED_USDC_1e6", seedUsdc);

        vm.startBroadcast(ownerPk);

        // ── TX 0: Deploy MizanPhantomOmnibusHook at canonical 0x...28C0 ──
        (bool okP, ) = CREATE2_DEPLOYER.call(abi.encodePacked(phantomSalt, phantomInit));
        require(okP && phantomAddr.code.length > 0, "Phantom CREATE2 failed");
        MizanPhantomOmnibusHook phantom = MizanPhantomOmnibusHook(payable(phantomAddr));

        // ── TX 1..3: Seed shared pure-spot ERC-6909 Omnibus (0.004 ETH + USDC) ──
        phantom.depositOmnibus{value: 0.004 ether}(address(0), 0.004 ether);
        if (seedUsdc > 0) {
            require(IERC20DeployAll(USDC).approve(phantomAddr, seedUsdc), "USDC approve failed");
            phantom.depositOmnibus(USDC, seedUsdc);
        }

        // ── TX 4..8: Register & seed ALL 5 100%-Halal V3-anchored live Mainnet pools! ──
        bytes32 pidUsdc = phantom.registerAndSeedPool(
            PoolKey(address(0), USDC, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spUsdc, V3_USDC_WETH_1BP, true, 10, 150, 50_000, 9900, 150, 1_000
        );
        bytes32 pidLink = phantom.registerAndSeedPool(
            PoolKey(address(0), LINK, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spLink, V3_LINK_WETH_30BP, true, 10, 300, 50_000, 9900, 150, 1_000
        );
        bytes32 pidWbtc = phantom.registerAndSeedPool(
            PoolKey(address(0), WBTC, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spWbtc, V3_WBTC_WETH_5BP, true, 10, 150, 50_000, 9900, 150, 1_000
        );
        bytes32 pidPaxg = phantom.registerAndSeedPool(
            PoolKey(address(0), PAXG, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spPaxg, V3_PAXG_WETH_30BP, true, 10, 250, 50_000, 9900, 150, 1_000
        );
        bytes32 pidUni = phantom.registerAndSeedPool(
            PoolKey(address(0), UNI, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spUni, V3_UNI_WETH_30BP, true, 10, 300, 50_000, 9900, 150, 1_000
        );

        // ── TX 9: Deploy multi-tenant zero-GASPRICE MizanDynamicFeeHook (`OWNER = expectedFactory`) ──
        (bool okH, ) = CREATE2_DEPLOYER.call(abi.encodePacked(sharedHookSalt, sharedHookInit));
        require(okH && sharedHookAddr.code.length > 0, "SharedHook CREATE2 failed");

        // ── TX 10: Deploy MizanHookFactory (`PROTOCOL_TREASURY = 0x404dD2db...`, 10% HWM licensing share!) ──
        MizanHookFactory factory = new MizanHookFactory(
            PM, MizanDynamicFeeHook(sharedHookAddr), PROTOCOL_TREASURY, 1_000
        );
        require(address(factory) == expectedFactory, "FACTORY NONCE MISMATCH!");

        vm.stopBroadcast();

        // Post-deploy invariant assertions (verified in BOTH dry-run AND live broadcast!)
        require(IStateViewAll(SV).getLiquidity(pidUsdc) == 1_000, "ETH/USDC L==1000");
        require(IStateViewAll(SV).getLiquidity(pidLink) == 1_000, "ETH/LINK L==1000");
        require(IStateViewAll(SV).getLiquidity(pidWbtc) == 1_000, "ETH/WBTC L==1000");
        require(IStateViewAll(SV).getLiquidity(pidPaxg) == 1_000, "ETH/PAXG L==1000");
        require(IStateViewAll(SV).getLiquidity(pidUni)  == 1_000, "ETH/UNI  L==1000");
        require(MizanDynamicFeeHook(sharedHookAddr).OWNER() == address(factory), "Factory owns SharedHook");

        emit log_named_bytes32("PID_PHANTOM_ETH_USDC", pidUsdc);
        emit log_named_bytes32("PID_PHANTOM_ETH_LINK", pidLink);
        emit log_named_bytes32("PID_PHANTOM_ETH_WBTC", pidWbtc);
        emit log_named_bytes32("PID_PHANTOM_ETH_PAXG", pidPaxg);
        emit log_named_bytes32("PID_PHANTOM_ETH_UNI",  pidUni);
    }
}
