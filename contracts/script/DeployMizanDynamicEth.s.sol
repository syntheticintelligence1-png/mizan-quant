// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";

interface VmScript {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IStateViewDeploy {
    function getSlot0(bytes32 poolId) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

/// @title DeployMizanDynamicEth
/// @notice Production CREATE2 (0x...28C0) Deployment Script for Ethereum Mainnet (Canary-First $1,000 -> $6,000).
/// @dev Uses canonical Arachnid Deterministic Deployment Proxy (`0x4e59b44847b379578588920cA78FbF26c0B4956C`):
///   1. Enforces strict COLD_OWNER (hardware wallet) != HOT_KEEPER (VPS key) key separation!
///   2. Mines CREATE2 salt matching exact `0x28C0` hook permission flags (`BEFORE_INIT|BEFORE_ADD_LIQ|BEFORE_SWAP|AFTER_SWAP`).
///   3. Deploys `MizanDynamicFeeHook` + `MizanBandManager` (`minWidthTicks=10`, `maxWidthTicks=1200`, `cooldown=30s`).
///   4. Configures native `ETH (address(0)) / USDC`, `tickSpacing = 10`, `fee = 0x800000`, live 3-pool atomic anchor median
///      (`v3 1bp` + `v3 5bp` + native `v4 ETH/USDC extsload`), and canary-default `sideCapUsd1e8 = 500e8` ($1,000 total).
///
/// Usage (dry-run simulation against live Ethereum Mainnet first, then broadcast with Etherscan + Sourcify verify!):
///   COLD_OWNER=0x... HOT_KEEPER=0x... CANARY_SIDE_USD=500 MAX_DEPLOY_BASEFEE_GWEI=1 \
///   forge script contracts/script/DeployMizanDynamicEth.s.sol \
///     --rpc-url "$ETH_READ_RPC" --broadcast --ledger --verify --etherscan-api-key "$ETHERSCAN_API_KEY" -vvv
///   # Also verify on Sourcify immediately after deploy so CoW / Tycho / Uniswap indexers trust the bytecode:
///   forge verify-contract --chain 1 --verifier sourcify <HOOK_ADDR> contracts/MizanDynamicFeeHook.sol:MizanDynamicFeeHook
///   forge verify-contract --chain 1 --verifier sourcify <MGR_ADDR> contracts/MizanBandManager.sol:MizanBandManager
contract DeployMizanDynamicEth {
    VmScript internal constant vm = VmScript(address(uint160(uint256(keccak256("hevm cheat code")))));

    // Canonical Ethereum Mainnet Addresses (verified bytecode on-chain)
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant ETH_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant ETH_STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    // Live 3-Pool Atomic Anchor Median (v3 1bp + v3 5bp + native v4 ETH/USDC)
    address internal constant V3_WETH_USDC_1BP = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_WETH_USDC_5BP = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    bytes32 internal constant V4_ETH_USDC_LIVE_PID =
        0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;

    event DeployedMizanV3(
        address indexed hook,
        address indexed bandManager,
        bytes32 indexed poolId,
        bytes32 create2Salt,
        uint64 initEthPx1e8,
        uint64 canarySideCapUsd1e8
    );

    function computeCreate2(bytes32 salt, bytes32 initCodeHash) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initCodeHash)))));
    }

    function run() external returns (MizanDynamicFeeHook hook, MizanBandManager manager, bytes32 pid) {
        address coldOwner = vm.envAddress("COLD_OWNER");
        address hotKeeper = vm.envAddress("HOT_KEEPER");
        require(coldOwner != address(0) && hotKeeper != address(0), "set COLD_OWNER and HOT_KEEPER");
        require(coldOwner != hotKeeper, "SECURITY: COLD_OWNER must NOT equal HOT_KEEPER!");

        // Pre-flight Gas Guard (Check #3): abort automatically if L1 baseFee exceeds cap (default 1 gwei = ~$1.50 deploy)
        uint256 maxBaseFeeGwei = 1;
        try vm.envUint("MAX_DEPLOY_BASEFEE_GWEI") returns (uint256 g) {
            if (g > 0 && g <= 100) maxBaseFeeGwei = g;
        } catch {}
        require(
            block.basefee <= maxBaseFeeGwei * 1 gwei,
            "ABORT: live baseFee exceeds MAX_DEPLOY_BASEFEE_GWEI - wait for <1 gwei!"
        );

        // Default canary = $500/side ($1,000 total); set CANARY_SIDE_USD=3000 when scaling to $6,000!
        uint64 sideUsd = 500;
        try vm.envUint("CANARY_SIDE_USD") returns (uint256 v) {
            if (v >= 100 && v <= 100_000) sideUsd = uint64(v);
        } catch {}
        uint64 sideCap1e8 = sideUsd * 1e8;

        // Fetch live Ethereum Mainnet ETH/USDC spot price from StateView
        (uint160 liveSqrtP, , , ) = IStateViewDeploy(ETH_STATE_VIEW).getSlot0(V4_ETH_USDC_LIVE_PID);
        require(liveSqrtP > 0, "live v4 anchor unreadable");
        uint64 liveEthPx1e8 = uint64(MizanDynamicMath.sqrtPriceX96ToPrice1e8(liveSqrtP, false, 12));

        uint16[5] memory weights = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        // Deterministic zero initSlot1 so CREATE2 address & Sourcify/Etherscan constructor args never shift across blocks!
        uint256 initSlot1 = 0;
        uint256 initSlotBal = uint256(sideCap1e8) | (uint256(sideCap1e8) << 51);

        bytes memory hookCtorArgs = abi.encode(
            ETH_POOL_MANAGER, coldOwner, hotKeeper, uint8(0x06), weights, initCov, initSlot1, initSlotBal, true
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

        vm.startBroadcast();

        // 1. Deploy MizanDynamicFeeHook deterministically via canonical CREATE2 proxy
        (bool ok, ) = CREATE2_DEPLOYER.call(abi.encodePacked(foundSalt, initCode));
        require(ok && predictedHook.code.length > 0 && predictedHook.code.length < 24_576, "hook deploy failed");
        hook = MizanDynamicFeeHook(predictedHook);

        // 2. Deploy MizanBandManager with strict COLD_OWNER / HOT_KEEPER separation
        manager = new MizanBandManager(
            coldOwner,
            hotKeeper,
            ETH_POOL_MANAGER,
            hook,
            10,    // minWidthTicks = 10 (1 tickSpacing for single-sided zero-taker-fee limit band!)
            1200,  // maxWidthTicks = 1200 (+/-6% max width guardrail)
            30     // 30s min recenter cooldown guardrail
        );

        // 3. Whitelist MizanBandManager as the sole sovereign LP (kills 100% JIT sniping!)
        hook.setWhitelistedLP(address(manager), true);
        hook.setOracleKeeper(hotKeeper, true);

        // 4. Configure canonical native ETH (address(0)) / USDC pool with tickSpacing = 10!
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
            sideCapUsd1e8: sideCap1e8,
            baseFeePips: 150,
            minFeePips: 100,
            maxFeePips: 50_000,
            sizeConvexKPips: 2_200,
            slacCapPermille: 330,
            slacRampPips: 600,
            staleSigmaPipsPerSqrtS: 150,
            oracleGraceSec: 24,
            hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250,
            jumpShieldMultE2: 100,
            priorityThresholdMwei: 500,
            prioritySlopePipsPerGwei: 150,
            maxPriorityPips: 1_500
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_1BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_5BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 2, invert: false, decDiffSigned: 12, v3Pool: address(0), v4PoolId: V4_ETH_USDC_LIVE_PID})
        ];
        hook.configurePool(key, cfg, anchors, liveEthPx1e8);
        manager.registerAndInitializePool(key, liveSqrtP, true);
        pid = manager.poolId();

        vm.stopBroadcast();

        emit DeployedMizanV3(address(hook), address(manager), pid, foundSalt, liveEthPx1e8, sideCap1e8);
    }
}
