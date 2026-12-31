// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanAlphaMath} from "../libs/MizanAlphaMath.sol";
import {MizanZeroCapUnlockExecutor} from "../MizanZeroCapUnlockExecutor.sol";

interface VmBaseDeploy {
    function envOr(string calldata name, uint256 defaultValue) external view returns (uint256);
    function envOr(string calldata name, address defaultValue) external view returns (address);
    function envOr(string calldata name, bool defaultValue) external view returns (bool);
    function getCode(string calldata artifactPath) external view returns (bytes memory);
    function startBroadcast(uint256 privateKey) external;
    function startBroadcast(address signer) external;
    function stopBroadcast() external;
}

interface IStateViewBaseDeploy {
    function getSlot0(bytes32 poolId)
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

interface IMizanOmnibusV3HookDeploy {
    struct OmnibusV3Config {
        bool active;
        bool v3Invert;
        bool spokeIsCurrency0;
        bool weekendOnly;
        bool comexAirGapEnabled;
        address v3Anchor;
        address lpVault;
        uint32 twapWindowSec;
        int24 halfWidthTicks;
        uint24 acqFeePips;
        uint24 recycleFeePips;
        uint24 sizeConvexKPips;
        uint24 overshootFeePips;
        uint24 maxFeePips;
        uint16 haircutBps;
        uint16 maxAnchorDivBps;
        uint16 maxPostDriftBps;
        uint128 restingLiq;
        int24 restingLo;
        int24 restingHi;
        uint256 restingHubSeedRaw;
        uint256 maxSpokeAcquireRaw;
    }

    struct BlackoutSchedule {
        bool enabled;
        bool enableMeanRevSkew;
        uint24 blackoutUndercutPips;
        uint24 makerAccumFeePips;
        uint24 makerShieldFeePips;
        uint16 excursionTriggerBps;
        uint160 friCloseSqrtP;
    }

    function DYNAMIC_FEE_FLAG() external view returns (uint24);
    function cloneFactory() external view returns (address);
    function setCloneFactory(address _cloneFactory) external;
    function setBlackoutConfig(bytes32 pid, BlackoutSchedule calldata bCfg) external;
}

interface IMizanCloneFactoryDeploy {
    struct CloneLaunchParams {
        string vaultName;
        string vaultSymbol;
        address asset;
        address baseToken;
        address daoTreasury;
        address feeRecipient;
        uint16 perfFeeBps;
        uint16 ujrahShareBps;
        uint256 initPx1e8;
        PoolKey poolKey;
        IMizanOmnibusV3HookDeploy.OmnibusV3Config poolCfg;
    }

    function launchVaultClone(CloneLaunchParams calldata p)
        external
        returns (address vaultClone, address splitterAddr, bytes32 pid);
}

/// @title DeployBaseSingularityStack
/// @notice Unified Base Mainnet (`chainId = 8453`) deployment script for the complete MIZAN Singularity Stack:
///   1. Engine #1 + #2: `MizanOmnibusV3Hook` mined to CREATE2 `0x...28C0` (`0` GASPRICE/BASEFEE/ORIGIN/COINBASE, `0` BeforeSwapDelta, `0%` fee)
///   2. Engine #4 Core: Immutable zero-admin `MizanAlphaVaultV2` implementation + `MizanCloneFactory` (`10%` Halal Ujrah splitter)
///   3. Engine #3: `MizanZeroCapUnlockExecutor` v2 (`$0`-capital V4 `unlock()` cyclic arb + Halal Firepit Knapsack, direct `OWNER = owner`)
///   4. Flagship Base Mainnet lazy-anchor Vault Clones (`mzWETH-USDC`, `mzTAO-WETH`, `mzAERO-WETH`, `mzEURC-WKND`)
///
/// Uses `vm.getCode()` + canonical `CREATE2_DEPLOYER` for hook/vault/factory to stay fast and memory-light under `via_ir = true`,
/// and direct `new MizanZeroCapUnlockExecutor(...)` so `OWNER` equals the broadcasting deployer EOA.
///
/// Dry-run simulation (ZERO broadcasts, ZERO secrets):
///   forge script contracts/script/DeployBaseSingularityStack.s.sol:DeployBaseSingularityStack --fork-url https://mainnet.base.org -vv
///
/// Live Base Mainnet broadcast (ONLY when you explicitly pass `--broadcast` and `BASE_DEPLOYER_PRIVATE_KEY`):
///   BASE_DEPLOYER_PRIVATE_KEY=0x... MIZAN_OWNER_ADDRESS=0x... MIZAN_KEEPER_ADDRESS=0x... \
///   forge script contracts/script/DeployBaseSingularityStack.s.sol:DeployBaseSingularityStack --rpc-url https://mainnet.base.org --broadcast --verify -vv
contract DeployBaseSingularityStack {
    VmBaseDeploy internal constant vm = VmBaseDeploy(address(uint160(uint256(keccak256("hevm cheat code")))));

    // Canonical Base Mainnet (chainId = 8453) Infrastructure
    address public constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address public constant BASE_V4_PM       = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address public constant BASE_STATE_VIEW  = 0xA3c0c9b65baD0b08107Aa264b0f3dB444b867A71;
    address public constant BASE_FIREPIT     = 0xFf77c0ED0B6b13A20446969107E5867abc46f53a;
    address public constant BASE_V3_ADAPTER  = 0xaBEA76658b205696d49B5F91b2a03536cB8A3bE1;
    address public constant BASE_V4_ADAPTER  = 0xc53DD825dedBE7814562528A1A30e8e5BCbB4b55;

    // Approved Pure-Spot Base Halal Tokens (strictly excludes AAVE, MORPHO, cbETH, wstETH, VVV)
    address public constant BASE_WETH  = 0x4200000000000000000000000000000000000006;
    address public constant BASE_USDC  = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address public constant BASE_EURC  = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address public constant BASE_PAXG  = 0xe904AEA5E1b110c9174728fA2efFc8aeD19E98Ef;
    address public constant BASE_TAO   = 0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67;
    address public constant BASE_AERO  = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address public constant BASE_UNI   = 0xc3De830EA07524a0761646a6a4e4be0e114a3C83;
    address public constant BASE_NOICE = 0x9Cb41FD9dC6891BAe8187029461bfAADF6CC0C69;
    address public constant BASE_CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;

    // Verified Live Base Mainnet Anchor Pools
    address public constant V3_WETH_USDC_5BP    = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    address public constant V3_TAO_WETH_30BP    = 0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A;
    address public constant V3_AERO_WETH_30BP   = 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf;
    address public constant V3_EURC_USDC_5BP    = 0x7279c08A36333e12c3Fc81747963264c100D66fB;

    // Default MIZAN Treasury (override via env vars if desired)
    address public constant DEFAULT_TREASURY   = 0x404dD2db07898c59a141C2454d03F505Ede64878;
    address public constant DEFAULT_SIM_KEEPER = 0x000000000000000000000000000000000000dEaD;

    uint160 public constant REQUIRED_HOOK_FLAGS = 0x28C0;
    uint160 public constant ALL_HOOK_MASK       = 0x3FFF;
    uint16  public constant DEFAULT_UJRAH_BPS   = 1000; // 10.0% Halal Ujrah software-licensing split
    uint16  public constant DEFAULT_PERF_FEE_BPS = 2000; // 20.0% alpha-only HWM Mudarabah fee

    bytes32 internal constant SALT_VAULT_IMPL   = keccak256("MIZAN_BASE_ALPHA_VAULT_V2_IMPL_v1");
    bytes32 internal constant SALT_CLONE_FACTORY = keccak256("MIZAN_BASE_CLONE_FACTORY_v1");

    event log_named_address(string key, address val);
    event log_named_bytes32(string key, bytes32 val);

    struct DeploymentSummary {
        address omnibusHook;
        bytes32 hookSalt;
        address vaultImpl;
        address cloneFactory;
        address zeroCapExecutor;
        address vaultWethUsdc;
        bytes32 pidWethUsdc;
        address vaultTaoWeth;
        bytes32 pidTaoWeth;
        address vaultAeroWeth;
        bytes32 pidAeroWeth;
        address vaultEurcUsdcWknd;
        bytes32 pidEurcUsdcWknd;
    }

    function _predictCreate2(bytes32 salt, bytes memory initCode) internal pure returns (address) {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, keccak256(initCode)))))
        );
    }

    function _deployCreate2(bytes32 salt, bytes memory initCode) internal returns (address deployed) {
        deployed = _predictCreate2(salt, initCode);
        if (deployed.code.length == 0) {
            (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
            require(ok && deployed.code.length > 0, "CREATE2 deploy failed");
        }
    }

    function _mineHookSalt(bytes memory initCode) internal pure returns (bytes32 salt, address predicted) {
        bytes32 initHash = keccak256(initCode);
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, bytes32(s), initHash))))
            );
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_HOOK_FLAGS) {
                return (bytes32(s), c);
            }
        }
        revert("CREATE2 0x28C0 hook salt not found");
    }

    function _makeCfg(
        bool spokeIsC0,
        bool weekendOnly,
        bool comexAirGap,
        address anchor,
        uint24 acqFee,
        uint24 recFee,
        uint24 sizeK,
        uint24 overFee,
        uint256 restingSeedRaw,
        uint256 maxAcqRaw
    ) internal pure returns (IMizanOmnibusV3HookDeploy.OmnibusV3Config memory) {
        return IMizanOmnibusV3HookDeploy.OmnibusV3Config({
            active: true,
            v3Invert: false,
            spokeIsCurrency0: spokeIsC0,
            weekendOnly: weekendOnly,
            comexAirGapEnabled: comexAirGap,
            v3Anchor: anchor,
            lpVault: address(0),
            twapWindowSec: 36,
            halfWidthTicks: 20,
            acqFeePips: acqFee,
            recycleFeePips: recFee,
            sizeConvexKPips: sizeK,
            overshootFeePips: overFee,
            maxFeePips: 50_000,
            haircutBps: 9900,
            maxAnchorDivBps: 250,
            maxPostDriftBps: 200,
            restingLiq: 0,
            restingLo: 0,
            restingHi: 0,
            restingHubSeedRaw: restingSeedRaw,
            maxSpokeAcquireRaw: maxAcqRaw
        });
    }

    function _launchFlagshipVaults(
        IMizanOmnibusV3HookDeploy hook,
        IMizanCloneFactoryDeploy factory,
        address treasury,
        uint256 pxWethUsdc,
        uint256 pxTaoWeth,
        uint256 pxAeroWeth,
        uint256 pxEurcUsdc,
        DeploymentSummary memory out
    ) internal {
        uint24 dynFlag = hook.DYNAMIC_FEE_FLAG();

        (out.vaultWethUsdc,, out.pidWethUsdc) = factory.launchVaultClone(
            IMizanCloneFactoryDeploy.CloneLaunchParams({
                vaultName: "Mizan Base WETH/USDC Alpha",
                vaultSymbol: "mzWETH-USDC",
                asset: BASE_USDC,
                baseToken: BASE_WETH,
                daoTreasury: address(0),
                feeRecipient: treasury,
                perfFeeBps: DEFAULT_PERF_FEE_BPS,
                ujrahShareBps: DEFAULT_UJRAH_BPS,
                initPx1e8: pxWethUsdc,
                poolKey: PoolKey(BASE_WETH, BASE_USDC, dynFlag, 10, address(hook)),
                poolCfg: _makeCfg(true, false, false, V3_WETH_USDC_5BP, 500, 350, 500, 2000, 500e6, 20_000e6)
            })
        );

        (out.vaultTaoWeth,, out.pidTaoWeth) = factory.launchVaultClone(
            IMizanCloneFactoryDeploy.CloneLaunchParams({
                vaultName: "Mizan Base TAO/WETH Meadow",
                vaultSymbol: "mzTAO-WETH",
                asset: BASE_WETH,
                baseToken: BASE_TAO,
                daoTreasury: address(0),
                feeRecipient: treasury,
                perfFeeBps: DEFAULT_PERF_FEE_BPS,
                ujrahShareBps: DEFAULT_UJRAH_BPS,
                initPx1e8: pxTaoWeth,
                poolKey: PoolKey(BASE_WETH, BASE_TAO, dynFlag, 10, address(hook)),
                poolCfg: _makeCfg(false, false, false, V3_TAO_WETH_30BP, 1800, 600, 1200, 4200, 0.15 ether, 15 ether)
            })
        );

        (out.vaultAeroWeth,, out.pidAeroWeth) = factory.launchVaultClone(
            IMizanCloneFactoryDeploy.CloneLaunchParams({
                vaultName: "Mizan Base AERO/WETH Meadow",
                vaultSymbol: "mzAERO-WETH",
                asset: BASE_WETH,
                baseToken: BASE_AERO,
                daoTreasury: address(0),
                feeRecipient: treasury,
                perfFeeBps: DEFAULT_PERF_FEE_BPS,
                ujrahShareBps: DEFAULT_UJRAH_BPS,
                initPx1e8: pxAeroWeth,
                poolKey: PoolKey(BASE_WETH, BASE_AERO, dynFlag, 10, address(hook)),
                poolCfg: _makeCfg(false, false, false, V3_AERO_WETH_30BP, 1800, 700, 1200, 4200, 0.15 ether, 500 ether)
            })
        );

        (out.vaultEurcUsdcWknd,, out.pidEurcUsdcWknd) = factory.launchVaultClone(
            IMizanCloneFactoryDeploy.CloneLaunchParams({
                vaultName: "Mizan Base EURC/USDC Weekend",
                vaultSymbol: "mzEURC-WKND",
                asset: BASE_USDC,
                baseToken: BASE_EURC,
                daoTreasury: address(0),
                feeRecipient: treasury,
                perfFeeBps: DEFAULT_PERF_FEE_BPS,
                ujrahShareBps: DEFAULT_UJRAH_BPS,
                initPx1e8: pxEurcUsdc,
                poolKey: PoolKey(BASE_EURC, BASE_USDC, dynFlag, 20, address(hook)),
                poolCfg: _makeCfg(true, true, true, V3_EURC_USDC_5BP, 600, 400, 500, 3000, 500e6, 25_000e6)
            })
        );

        (uint160 eurcSp,,,) = IStateViewBaseDeploy(BASE_STATE_VIEW).getSlot0(out.pidEurcUsdcWknd);
        hook.setBlackoutConfig(
            out.pidEurcUsdcWknd,
            IMizanOmnibusV3HookDeploy.BlackoutSchedule({
                enabled: true,
                enableMeanRevSkew: true,
                blackoutUndercutPips: 380,
                makerAccumFeePips: 50,
                makerShieldFeePips: 6_000,
                excursionTriggerBps: 20,
                friCloseSqrtP: eurcSp
            })
        );
    }

    function run() external returns (DeploymentSummary memory out) {
        require(block.chainid == 8453, "Must target Base Mainnet (chainId = 8453)");

        uint256 pk = vm.envOr("BASE_DEPLOYER_PRIVATE_KEY", uint256(0));
        address owner = vm.envOr("MIZAN_OWNER_ADDRESS", DEFAULT_TREASURY);
        address keeper = vm.envOr("MIZAN_KEEPER_ADDRESS", DEFAULT_SIM_KEEPER);
        address treasury = vm.envOr("MIZAN_TREASURY_ADDRESS", owner);
        bool launchVaults = vm.envOr("MIZAN_LAUNCH_VAULTS", true);
        require(owner != address(0) && keeper != address(0) && owner != keeper, "Invalid owner/keeper");

        // Pre-read live Base anchor spot/TWAP prices before broadcast
        uint256 pxWethUsdc = MizanAlphaMath.readV3AnchorPrice1e8(
            V3_WETH_USDC_5BP, MizanAlphaMath.resolveV3Invert(V3_WETH_USDC_5BP, BASE_USDC, false), 18, 6
        );
        uint256 pxTaoWeth = MizanAlphaMath.readV3AnchorPrice1e8(
            V3_TAO_WETH_30BP, MizanAlphaMath.resolveV3Invert(V3_TAO_WETH_30BP, BASE_WETH, false), 18, 18
        );
        uint256 pxAeroWeth = MizanAlphaMath.readV3AnchorPrice1e8(
            V3_AERO_WETH_30BP, MizanAlphaMath.resolveV3Invert(V3_AERO_WETH_30BP, BASE_WETH, false), 18, 18
        );
        uint256 pxEurcUsdc = MizanAlphaMath.readV3AnchorPrice1e8(
            V3_EURC_USDC_5BP, MizanAlphaMath.resolveV3Invert(V3_EURC_USDC_5BP, BASE_USDC, false), 6, 6
        );
        require(pxWethUsdc > 0 && pxTaoWeth > 0 && pxAeroWeth > 0 && pxEurcUsdc > 0, "Anchor price read failed");

        bytes memory hookInit = abi.encodePacked(
            vm.getCode("MizanOmnibusV3Hook.sol:MizanOmnibusV3Hook"), abi.encode(BASE_V4_PM, owner, keeper)
        );
        (bytes32 salt, address predictedHook) = _mineHookSalt(hookInit);
        out.hookSalt = salt;

        bytes memory vaultImplInit = abi.encodePacked(
            vm.getCode("MizanAlphaVaultV2.sol:MizanAlphaVaultV2"),
            abi.encode(address(0), address(0), address(0), bytes32(0), address(0), false, address(0), uint16(0), uint256(0), "", "")
        );
        address predictedVaultImpl = _predictCreate2(SALT_VAULT_IMPL, vaultImplInit);

        bytes memory factoryInit = abi.encodePacked(
            vm.getCode("MizanCloneFactory.sol:MizanCloneFactory"),
            abi.encode(BASE_V4_PM, predictedHook, predictedVaultImpl, treasury, DEFAULT_UJRAH_BPS)
        );

        if (pk != 0) vm.startBroadcast(pk);
        else vm.startBroadcast(owner);

        // 1. MizanOmnibusV3Hook at mined 0x...28C0 address
        out.omnibusHook = _deployCreate2(salt, hookInit);
        IMizanOmnibusV3HookDeploy hook = IMizanOmnibusV3HookDeploy(out.omnibusHook);

        // 2. Zero-admin immutable MizanAlphaVaultV2 implementation
        out.vaultImpl = _deployCreate2(SALT_VAULT_IMPL, vaultImplInit);

        // 3. MizanCloneFactory (10% Ujrah splitter) wired into shared hook
        out.cloneFactory = _deployCreate2(SALT_CLONE_FACTORY, factoryInit);
        hook.setCloneFactory(out.cloneFactory);

        // 4. Engine #3 MizanZeroCapUnlockExecutor v2 (direct deploy so OWNER == broadcaster)
        address[] memory halal = new address[](7);
        halal[0] = BASE_USDC;
        halal[1] = BASE_EURC;
        halal[2] = BASE_PAXG;
        halal[3] = BASE_TAO;
        halal[4] = BASE_AERO;
        halal[5] = BASE_NOICE;
        halal[6] = BASE_CBBTC;
        MizanZeroCapUnlockExecutor executor = new MizanZeroCapUnlockExecutor(
            BASE_V4_PM, BASE_WETH, BASE_UNI, BASE_V3_ADAPTER, BASE_V4_ADAPTER, BASE_FIREPIT, halal
        );
        out.zeroCapExecutor = address(executor);

        // 5. Launch 4 flagship Base lazy-anchor Vault Clones (zero capital required during deployment)
        if (launchVaults) {
            _launchFlagshipVaults(
                hook,
                IMizanCloneFactoryDeploy(out.cloneFactory),
                treasury,
                pxWethUsdc,
                pxTaoWeth,
                pxAeroWeth,
                pxEurcUsdc,
                out
            );
        }

        vm.stopBroadcast();

        require((uint160(out.omnibusHook) & ALL_HOOK_MASK) == REQUIRED_HOOK_FLAGS, "Hook flags mismatch");
        require(hook.cloneFactory() == out.cloneFactory, "CloneFactory not wired");
        require(executor.OWNER() == owner, "Executor owner mismatch");

        emit log_named_address("MizanOmnibusV3Hook (0x...28C0)", out.omnibusHook);
        emit log_named_bytes32("MizanOmnibusV3Hook CREATE2 salt", out.hookSalt);
        emit log_named_address("MizanAlphaVaultV2 Implementation", out.vaultImpl);
        emit log_named_address("MizanCloneFactory", out.cloneFactory);
        emit log_named_address("MizanZeroCapUnlockExecutor v2", out.zeroCapExecutor);
        if (launchVaults) {
            emit log_named_address("Vault: mzWETH-USDC", out.vaultWethUsdc);
            emit log_named_bytes32("PoolId: WETH/USDC", out.pidWethUsdc);
            emit log_named_address("Vault: mzTAO-WETH", out.vaultTaoWeth);
            emit log_named_bytes32("PoolId: TAO/WETH", out.pidTaoWeth);
            emit log_named_address("Vault: mzAERO-WETH", out.vaultAeroWeth);
            emit log_named_bytes32("PoolId: AERO/WETH", out.pidAeroWeth);
            emit log_named_address("Vault: mzEURC-WKND", out.vaultEurcUsdcWknd);
            emit log_named_bytes32("PoolId: EURC/USDC Wknd", out.pidEurcUsdcWknd);
        }
    }
}
