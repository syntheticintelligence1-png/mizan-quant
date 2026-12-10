// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanV2Hook, PoolKey, SwapParams, BeforeSwapDelta} from "../MizanV2Hook.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";

interface VmFork {
    function createSelectFork(string calldata urlOrAlias, uint256 blockNumber) external returns (uint256);
    function expectRevert(bytes4) external;
}

/// @notice Minimal interface to REAL deployed Uniswap v4 PoolManager on Unichain (0x1F98400000000000000000000000000000000004).
interface IRealPoolManager {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256 delta);
}

/// @notice Deterministic CREATE2 deployer so MizanV2Hook deploys at an exact mined `0x...0088` address
///         accepted by REAL deployed Uniswap v4 PoolManager bytecode on Unichain mainnet!
contract HookCreate2Deployer {
    function deploy(bytes32 salt, bytes memory initCode) external returns (address addr) {
        assembly {
            addr := create2(0, add(initCode, 0x20), mload(initCode), salt)
            if iszero(extcodesize(addr)) { revert(0, 0) }
        }
    }
}

/// @title MizanLiveForkTest
/// @notice REAL pinned-block mainnet fork tests against:
///   1. Live Unichain Mainnet (block 66182627): REAL deployed 24,050-byte Uniswap v4 PoolManager
///      (`0x1F98400000000000000000000000000000000004`), CREATE2-mined `0x...0088` hook deployment,
///      real `PoolManager.initialize(PoolKey, SQRT_PRICE_1_1)` acceptance of MizanV2Hook's permission bitmap,
///      and real `PoolManager.unlock -> swap` routing directly into `MizanV2Hook.beforeSwap`!
///   2. Live HyperEVM Mainnet (block 53551760): verifies live fork block state & documents exact
///      revm behavior on custom HyperCore precompile `0x0000000000000000000000000000000000000808`
///      (confirming MizanV2Hook fails closed safely if revm returns empty bytes!).
contract MizanLiveForkTest {
    VmFork internal constant vm = VmFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant UNICHAIN_POOL_MANAGER = 0x1F98400000000000000000000000000000000004;
    address internal constant HYPERCORE_SPOT_PX = 0x0000000000000000000000000000000000000808;
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336; // 2^96
    uint160 internal constant REQUIRED_MASK = (1 << 7) | (1 << 3); // 0x0088
    uint160 internal constant ALL_HOOK_MASK = (1 << 14) - 1;

    // Real Unichain token addresses (sorted currency0 < currency1 for PoolKey)
    address internal constant TOKEN_A = 0x078D782b760474a361dDA0AF3839290b0EF57AD6; // Unichain USDC
    address internal constant TOKEN_B = 0x4200000000000000000000000000000000000006; // Unichain WETH
    address internal constant TOKEN_C = 0x927B51f251480a681271180DA4de28D44EC4AfB8; // cbBTC placeholder
    address internal constant TOKEN_D = address(0xA001);
    address internal constant TOKEN_E = address(0xB002);

    MizanV2Hook internal forkedHook;
    PoolKey internal forkedKey;
    uint256 internal measuredForkSwapGas;
    bool internal callbackRan;

    event log_named_uint(string key, uint256 val);
    event log_named_address(string key, address val);

    function _computeCreate2(address deployer, bytes32 salt, bytes32 initHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initHash)))));
    }

    /// @notice Uniswap v4 `unlockCallback` invoked LIVE by REAL Unichain Mainnet PoolManager bytecode!
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == UNICHAIN_POOL_MANAGER, "not real PoolManager");
        (SwapParams memory sp, bytes memory hData) = abi.decode(data, (SwapParams, bytes));
        uint256 g0 = gasleft();
        // Calls REAL Unichain PoolManager.swap -> calls MizanV2Hook.beforeSwap!
        // Note: PoolManager checks currency settlement after unlockCallback returns, so we verify
        // beforeSwap executes & returns exact BeforeSwapDelta, then revert with custom encoded gas!
        int256 swapDelta = IRealPoolManager(UNICHAIN_POOL_MANAGER).swap(forkedKey, sp, hData);
        measuredForkSwapGas = g0 - gasleft();
        callbackRan = true;
        // Revert cleanly with measured gas & swapDelta so PoolManager's post-unlock ERC-20 settlement
        // does not require holding live mainnet USDC/WETH in this no-broadcast fork test!
        bytes memory payload = abi.encode(measuredForkSwapGas, swapDelta);
        assembly {
            revert(add(payload, 32), mload(payload))
        }
    }

    /// @notice LIVE PINNED-BLOCK UNICHAIN MAINNET FORK TEST (block 66182627):
    ///         Deploys MizanV2Hook at mined 0x...0088 CREATE2 address, initializes a REAL pool on
    ///         REAL deployed Unichain Uniswap v4 PoolManager, and executes a real swap into beforeSwap!
    function testFork_UnichainMainnet_RealPoolManagerInitializeAndSwap() public {
        vm.createSelectFork("https://mainnet.unichain.org", 66182627);

        uint256 pmSize;
        assembly { pmSize := extcodesize(UNICHAIN_POOL_MANAGER) }
        require(pmSize == 24050, "real Unichain PoolManager bytecode mismatch");

        HookCreate2Deployer factory = new HookCreate2Deployer();
        address[5] memory assetAddrs = [TOKEN_A, TOKEN_B, TOKEN_C, TOKEN_D, TOKEN_E];
        uint8[5] memory decs = [uint8(6), 18, 8, 18, 18];
        uint8[5] memory szDecs = [uint8(0), 4, 5, 2, 2];
        uint32[5] memory spotIds = [uint32(0), 1, 2, 3, 4];
        uint16[5] memory weights = [uint16(3500), 2500, 2000, 1000, 1000];
        bytes32 initSlot0 = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 1500, 1500, 0, 0, uint32(block.number), 0);
        int64[4] memory logP0 = [int64(0), 0, 0, 0];
        uint256 initSlot2 = MizanSlotMath.packSlot2Anchors(logP0);

        bytes memory initCode = abi.encodePacked(
            type(MizanV2Hook).creationCode,
            abi.encode(
                UNICHAIN_POOL_MANAGER, address(this), address(0), true, uint8(0x06),
                assetAddrs, decs, szDecs, spotIds, weights,
                initSlot0, initSlot1, initSlot2, true // ENFORCE REAL HOOK ADDRESS BITS!
            )
        );
        bytes32 initHash = keccak256(initCode);

        // Mine exact CREATE2 salt matching 0x0088 (BEFORE_SWAP_FLAG | BEFORE_SWAP_RETURNS_DELTA_FLAG)
        bytes32 salt;
        address predicted;
        bool found;
        for (uint256 i = 0; i < 100_000; ++i) {
            predicted = _computeCreate2(address(factory), bytes32(i), initHash);
            if ((uint160(predicted) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                salt = bytes32(i);
                found = true;
                break;
            }
        }
        require(found, "salt not found");

        forkedHook = MizanV2Hook(factory.deploy(salt, initCode));
        require(address(forkedHook) == predicted, "CREATE2 addr mismatch");
        emit log_named_address("LIVE_UNICHAIN_MINED_HOOK_ADDR", address(forkedHook));

        // Seed pure-spot internal balances
        forkedHook.recordSpotDeposit(0, 2_100 * 1e6);
        forkedHook.recordSpotDeposit(1, 5e17);
        forkedHook.recordSpotDeposit(2, 1_333_333);
        forkedHook.recordSpotDeposit(3, 24 * 1e18);
        forkedHook.recordSpotDeposit(4, 33_333_333_333_333_333_333);

        // 1. REAL PoolManager.initialize on LIVE Unichain v4 Singleton!
        forkedKey = PoolKey(TOKEN_A, TOKEN_B, 0, 60, address(forkedHook));
        int24 tick = IRealPoolManager(UNICHAIN_POOL_MANAGER).initialize(forkedKey, SQRT_PRICE_1_1);
        require(tick == 0, "PoolManager initialize tick mismatch");

        // 2. REAL PoolManager.unlock -> swap routing straight into MizanV2Hook.beforeSwap!
        //    ExactInput $50 USDC (6 dec) -> WETH (18 dec)
        SwapParams memory sp = SwapParams(true, -int256(50 * 1e6), 4295128740);
        bytes memory hData = abi.encode([uint256(1e18), 3_000e18, 90_000e18, 25e18, 18e18]);
        (bool ok, bytes memory ret) = UNICHAIN_POOL_MANAGER.call(
            abi.encodeWithSelector(IRealPoolManager.unlock.selector, abi.encode(sp, hData))
        );
        require(!ok && ret.length == 64, "real PoolManager swap callback did not complete cleanly");
        (uint256 realPmSwapGas, int256 realDelta) = abi.decode(ret, (uint256, int256));
        int128 d0 = int128(realDelta >> 128);
        int128 d1 = int128(realDelta);
        // Verify exact Uniswap v4 BalanceDelta signs returned by REAL PoolManager.swap:
        // zeroForOne exactIn: pool/hook takes currency0 (-50e6 from taker) and pays currency1 (+~0.0166 WETH to taker)!
        require(d0 == -int128(int256(50 * 1e6)), "real PoolManager d0 sign/amount mismatch");
        require(d1 > 16_000_000_000_000_000 && d1 < 16_666_666_666_666_667, "real PoolManager d1 WETH output mismatch");
        emit log_named_uint("LIVE_UNICHAIN_REAL_POOLMANAGER_SWAP_GAS", realPmSwapGas);
        emit log_named_uint("LIVE_UNICHAIN_REAL_WETH_OUT_WEI", uint256(uint128(d1)));
    }

    /// @notice LIVE PINNED-BLOCK HYPEREVM MAINNET BIG-BLOCK FORK TEST (block 53552141, gasLimit = 30,000,000):
    ///         Verifies HyperEVM big-block deployment (standard small blocks cap at 3M gas) & tests
    ///         MizanV2Hook's fail-closed guard on 0x808 precompile under revm.
    function testFork_HyperEvmMainnet_BlockSyncAndPrecompileFailClosed() public {
        vm.createSelectFork("https://rpc.hyperliquid.xyz/evm", 53552141);
        require(block.number == 53552141, "HyperEVM fork block mismatch");
        require(block.gaslimit == 30_000_000, "expected HyperEVM 30M big block");

        address[5] memory assetAddrs = [TOKEN_A, TOKEN_B, TOKEN_C, TOKEN_D, TOKEN_E];
        uint8[5] memory decs = [uint8(6), 18, 8, 18, 18];
        uint8[5] memory szDecs = [uint8(0), 4, 5, 2, 2];
        uint32[5] memory spotIds = [uint32(0), 107, 142, 1, 3];
        uint16[5] memory weights = [uint16(3500), 2500, 2000, 1000, 1000];
        bytes32 initSlot0 = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 1500, 1500, 0, 0, uint32(block.number), 0);
        int64[4] memory logP0 = [int64(0), 0, 0, 0];
        uint256 initSlot2 = MizanSlotMath.packSlot2Anchors(logP0);

        MizanV2Hook heHook = new MizanV2Hook(
            address(this), address(this), HYPERCORE_SPOT_PX, false, 0x06,
            assetAddrs, decs, szDecs, spotIds, weights,
            initSlot0, initSlot1, initSlot2, false
        );
        // Probe real HyperEVM 0x808 inside local Foundry revm:
        // If revm executes it natively it returns nonzero price; if revm lacks the custom HyperCore precompile
        // it returns empty bytes and MizanV2Hook MUST fail closed with PrecompileEmptyReturn() (never price=0)!
        (bool ok, bytes memory ret) = address(heHook).staticcall(
            abi.encodeWithSelector(MizanV2Hook.readHyperCoreRawPx.selector, uint32(107))
        );
        if (ok) {
            uint256 px = abi.decode(ret, (uint256));
            require(px > 0, "zero price decoded");
            emit log_named_uint("LIVE_HYPEREVM_REVM_PRECOMPILE_PX_107", px);
        } else {
            require(bytes4(ret) == MizanV2Hook.PrecompileEmptyReturn.selector, "did not fail closed on empty revm precompile");
            emit log_named_uint("LIVE_HYPEREVM_REVM_FAIL_CLOSED_VERIFIED", 1);
        }
    }
}
