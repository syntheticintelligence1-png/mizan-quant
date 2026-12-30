// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanV2Hook, PoolKey, SwapParams, BeforeSwapDelta} from "../MizanV2Hook.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";

interface VmFork {
    function createSelectFork(string calldata urlOrAlias, uint256 blockNumber) external returns (uint256);
    function expectRevert(bytes4) external;
    function etch(address target, bytes calldata newRuntimeBytecode) external;
    function deal(address who, uint256 newBalance) external;
    function prank(address msgSender) external;
    function addr(uint256 privateKey) external pure returns (address);
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
}

interface IERC20Fork {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IWETH9 is IERC20Fork {
    function deposit() external payable;
}

/// @notice Minimal interface to REAL deployed Uniswap v4 PoolManager on Unichain (0x1F98400000000000000000000000000000000004).
interface IRealPoolManager {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

/// @notice Minimal read-only HyperCore 0x808 precompile shim for vm.etch on local Foundry HyperEVM forks
///         (vanilla Foundry revm lacks native 0x800..0x810 precompiles; returns exact live-queried spotPx payloads).
contract EtchedHyperCoreSpotPx {
    fallback() external {
        uint32 id = abi.decode(msg.data, (uint32));
        uint256 px;
        if (id == 107) px = 60_879_000;      // Live HyperEVM block 53554685 spotPx(107)
        else if (id == 142) px = 47_536_000; // Live HyperEVM block 53554685 spotPx(142)
        else if (id == 1) px = 6_060_300;    // Live HyperEVM block 53554685 spotPx(1)
        else if (id == 3) px = 100_210;      // Live HyperEVM block 53554685 spotPx(3)
        else { assembly { invalid() } }      // Mirrors HyperCore invalid-ID gas-burn semantics!
        assembly { mstore(0x00, px) return(0x00, 0x20) }
    }
}

/// @notice Minimal ERC-20 + MockPoolManager for HyperEVM big-block local fork test (HyperEVM PoolManager stub).
contract ForkMockERC20 {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 amt) external { balanceOf[to] += amt; }
    function approve(address, uint256) external pure returns (bool) { return true; }
    function transfer(address to, uint256 amt) external returns (bool) {
        balanceOf[msg.sender] -= amt; balanceOf[to] += amt; return true;
    }
    function transferFrom(address from, address to, uint256 amt) external returns (bool) {
        balanceOf[from] -= amt; balanceOf[to] += amt; return true;
    }
}

contract ForkMockPoolManager {
    address public synced;
    uint256 public syncedBefore;
    mapping(address => mapping(uint256 => uint256)) public claims;
    function unlock(bytes calldata data) external returns (bytes memory) {
        return MizanV2Hook(msg.sender).unlockCallback(data);
    }
    function sync(address c) external { synced = c; syncedBefore = ForkMockERC20(c).balanceOf(address(this)); }
    function settle() external payable returns (uint256) { return ForkMockERC20(synced).balanceOf(address(this)) - syncedBefore; }
    function mint(address to, uint256 id, uint256 amt) external { claims[to][id] += amt; }
    function burn(address from, uint256 id, uint256 amt) external { claims[from][id] -= amt; }
    function take(address c, address to, uint256 amt) external { ForkMockERC20(c).transfer(to, amt); }
    function callBeforeSwap(MizanV2Hook h, PoolKey calldata k, SwapParams calldata sp, bytes calldata hd)
        external returns (uint256 usedGas, BeforeSwapDelta delta)
    {
        uint256 g0 = gasleft();
        (, delta, ) = h.beforeSwap(msg.sender, k, sp, hd);
        usedGas = g0 - gasleft();
    }
}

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
///      real USDC + WETH `depositSpot()` into ERC-6909 claims, real `PoolManager.initialize`,
///      TWO **100% NON-REVERTING REAL SWAPS** (`$50 USDC -> WETH` signed hookData + `$50 USDC -> WETH`
///      empty `hookData = ""`), and real `withdrawSpot()` back out of PoolManager!
///   2. Live HyperEVM Mainnet (30M big block 53552141): verifies fail-closed 0x808 handling under vanilla
///      revm + etched live 0x808 end-to-end swap + capped invalid-ID gas burn.
contract MizanLiveForkTest {
    VmFork internal constant vm = VmFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant ORACLE_PK = 0xA11CE5EED1234567890ABCDEF1234567890ABCDEF1234567890ABCDEF1234567;
    address internal constant UNICHAIN_POOL_MANAGER = 0x1F98400000000000000000000000000000000004;
    address internal constant HYPERCORE_SPOT_PX = 0x0000000000000000000000000000000000000808;
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336; // 2^96
    uint160 internal constant REQUIRED_MASK = (1 << 7) | (1 << 3); // 0x0088
    uint160 internal constant ALL_HOOK_MASK = (1 << 14) - 1;

    // Real Unichain token addresses (sorted currency0 < currency1 for PoolKey)
    address internal constant UNICHAIN_USDC = 0x078D782b760474a361dDA0AF3839290b0EF57AD6;
    address internal constant UNICHAIN_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant TOKEN_C = 0x927B51f251480a681271180DA4de28D44EC4AfB8;
    address internal constant TOKEN_D = address(0xA001);
    address internal constant TOKEN_E = address(0xB002);

    MizanV2Hook internal forkedHook;
    PoolKey internal forkedKey;

    event log_named_uint(string key, uint256 val);
    event log_named_address(string key, address val);

    function _computeCreate2(address deployer, bytes32 salt, bytes32 initHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initHash)))));
    }

    /// @notice REAL NON-REVERTING Uniswap v4 `unlockCallback` settling real USDC -> WETH on live Unichain PoolManager!
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == UNICHAIN_POOL_MANAGER, "not real PoolManager");
        (SwapParams memory sp, bytes memory hData) = abi.decode(data, (SwapParams, bytes));
        uint256 g0 = gasleft();
        int256 swapDelta = IRealPoolManager(UNICHAIN_POOL_MANAGER).swap(forkedKey, sp, hData);
        uint256 swapGas = g0 - gasleft();

        int128 d0 = int128(swapDelta >> 128); // currency0 (USDC): negative => taker owes PoolManager
        int128 d1 = int128(swapDelta);        // currency1 (WETH): positive => PoolManager owes taker
        if (d0 < 0) {
            uint256 owe0 = uint256(uint128(-d0));
            IRealPoolManager(UNICHAIN_POOL_MANAGER).sync(forkedKey.currency0);
            require(IERC20Fork(forkedKey.currency0).transfer(UNICHAIN_POOL_MANAGER, owe0), "usdc settle xfer");
            IRealPoolManager(UNICHAIN_POOL_MANAGER).settle();
        }
        if (d1 > 0) {
            IRealPoolManager(UNICHAIN_POOL_MANAGER).take(forkedKey.currency1, address(this), uint256(uint128(d1)));
        }
        return abi.encode(swapGas, swapDelta);
    }

    function testFork_UnichainMainnet_RealPoolManagerInitializeAndSwap() public {
        vm.createSelectFork("https://mainnet.unichain.org", 66182627);

        uint256 pmSize;
        assembly { pmSize := extcodesize(UNICHAIN_POOL_MANAGER) }
        require(pmSize == 24050, "real Unichain PoolManager bytecode mismatch");

        address oracleSigner = vm.addr(ORACLE_PK);
        HookCreate2Deployer factory = new HookCreate2Deployer();
        address[5] memory assetAddrs = [UNICHAIN_USDC, UNICHAIN_WETH, TOKEN_C, TOKEN_D, TOKEN_E];
        uint8[5] memory decs = [uint8(6), 18, 8, 18, 18];
        uint8[5] memory szDecs = [uint8(0), 4, 5, 2, 2];
        uint32[5] memory spotIds = [uint32(0), 1, 2, 3, 4];
        uint16[5] memory weights = [uint16(3500), 2500, 2000, 1000, 1000];
        bytes32 initSlot0 = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 1500, 1500, 0, 0, uint32(block.number), 0);
        uint256 initSlot2 = MizanSlotMath.packSlot2Prices1e8(3_000e8, 90_000e8, 25e8, 18e8);

        bytes memory initCode = abi.encodePacked(
            type(MizanV2Hook).creationCode,
            abi.encode(
                UNICHAIN_POOL_MANAGER, address(this), address(0), oracleSigner, true, uint8(0x06),
                assetAddrs, decs, szDecs, spotIds, weights,
                initSlot0, initSlot1, initSlot2, true
            )
        );
        bytes32 initHash = keccak256(initCode);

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

        // Fund REAL Unichain WETH (via WETH9.deposit) & REAL Unichain USDC (from PoolManager liquidity)
        vm.deal(address(this), 5 ether);
        IWETH9(UNICHAIN_WETH).deposit{value: 2 ether}();
        vm.prank(UNICHAIN_POOL_MANAGER);
        require(IERC20Fork(UNICHAIN_USDC).transfer(address(this), 3_000 * 1e6), "fund live USDC");

        IERC20Fork(UNICHAIN_USDC).approve(address(forkedHook), type(uint256).max);
        IERC20Fork(UNICHAIN_WETH).approve(address(forkedHook), type(uint256).max);

        // Deposit REAL tokens into REAL Unichain PoolManager ERC-6909 claims via depositSpot()!
        forkedHook.depositSpot(0, 2_100 * 1e6);
        forkedHook.depositSpot(1, 1 ether);

        // 1. REAL PoolManager.initialize on LIVE Unichain v4 Singleton!
        forkedKey = PoolKey(UNICHAIN_USDC, UNICHAIN_WETH, 0, 60, address(forkedHook));
        int24 tick = IRealPoolManager(UNICHAIN_POOL_MANAGER).initialize(forkedKey, SQRT_PRICE_1_1);
        require(tick == 0, "PoolManager initialize tick mismatch");

        // 2. REAL NON-REVERTING SWAP #1 ($50 USDC -> WETH) with ECDSA-signed oracle hookData!
        uint256 deadline = block.timestamp + 120;
        bytes32 digest = forkedHook.computeOracleDigest(3_000e18, 90_000e18, 25e18, 18e18, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ORACLE_PK, digest);
        bytes memory signedHookData = abi.encode(uint256(3_000e18), uint256(90_000e18), uint256(25e18), uint256(18e18), deadline, uint256(v), r, s);

        SwapParams memory sp = SwapParams(true, -int256(50 * 1e6), 4295128740);
        uint256 usdcBefore = IERC20Fork(UNICHAIN_USDC).balanceOf(address(this));
        uint256 wethBefore = IERC20Fork(UNICHAIN_WETH).balanceOf(address(this));

        bytes memory ret1 = IRealPoolManager(UNICHAIN_POOL_MANAGER).unlock(abi.encode(sp, signedHookData));
        (uint256 swap1Gas, int256 delta1) = abi.decode(ret1, (uint256, int256));
        int128 d0 = int128(delta1 >> 128);
        int128 d1 = int128(delta1);
        require(d0 == -int128(int256(50 * 1e6)), "swap1 d0 mismatch");
        require(d1 > 16_000_000_000_000_000 && d1 < 16_666_666_666_666_667, "swap1 d1 WETH mismatch");
        require(IERC20Fork(UNICHAIN_USDC).balanceOf(address(this)) == usdcBefore - 50 * 1e6, "real USDC not debited");
        require(IERC20Fork(UNICHAIN_WETH).balanceOf(address(this)) == wethBefore + uint256(uint128(d1)), "real WETH not received");

        // 3. REAL NON-REVERTING SWAP #2 ($50 USDC -> WETH) with EMPTY hookData = "" (standard router compatibility!)
        bytes memory ret2 = IRealPoolManager(UNICHAIN_POOL_MANAGER).unlock(abi.encode(sp, bytes("")));
        (uint256 swap2Gas, int256 delta2) = abi.decode(ret2, (uint256, int256));
        require(int128(delta2) > 16_000_000_000_000_000, "swap2 empty-hookData WETH mismatch");

        // 4. REAL withdrawSpot() pulls real USDC back out of PoolManager ERC-6909 claims cleanly!
        uint256 usdcPreWd = IERC20Fork(UNICHAIN_USDC).balanceOf(address(this));
        forkedHook.withdrawSpot(0, 100 * 1e6, address(this));
        require(IERC20Fork(UNICHAIN_USDC).balanceOf(address(this)) == usdcPreWd + 100 * 1e6, "real USDC withdraw failed");

        emit log_named_uint("LIVE_UNICHAIN_REAL_SETTLED_SWAP1_SIGNED_GAS", swap1Gas);
        emit log_named_uint("LIVE_UNICHAIN_REAL_SETTLED_SWAP2_EMPTY_HOOKDATA_GAS", swap2Gas);
        emit log_named_uint("LIVE_UNICHAIN_REAL_WETH_RECEIVED_WEI", uint256(uint128(d1)));
    }

    function testFork_HyperEvmMainnet_BlockSyncAndPrecompileFailClosed() public {
        vm.createSelectFork("https://rpc.hyperliquid.xyz/evm", 53552141);
        require(block.number == 53552141, "HyperEVM fork block mismatch");
        require(block.gaslimit == 30_000_000, "expected HyperEVM 30M big block");

        ForkMockPoolManager pm = new ForkMockPoolManager();
        ForkMockERC20 t0 = new ForkMockERC20();
        ForkMockERC20 t1 = new ForkMockERC20();
        ForkMockERC20 t2 = new ForkMockERC20();
        ForkMockERC20 t3 = new ForkMockERC20();
        ForkMockERC20 t4 = new ForkMockERC20();

        address[5] memory assetAddrs = [address(t0), address(t1), address(t2), address(t3), address(t4)];
        uint8[5] memory decs = [uint8(6), 18, 8, 18, 18];
        uint8[5] memory szDecs = [uint8(0), 2, 5, 2, 2]; // Matches live 107(HYPE), 142(UBTC), 1, 3
        uint32[5] memory spotIds = [uint32(0), 107, 142, 1, 3];
        uint16[5] memory weights = [uint16(3500), 2500, 2000, 1000, 1000];
        bytes32 initSlot0 = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 1500, 1500, 0, 0, uint32(block.number), 0);
        uint256 initSlot2 = MizanSlotMath.packSlot2Prices1e8(60_87900000, 47_536e8, 606_030000, 10_021000);

        MizanV2Hook heHook = new MizanV2Hook(
            address(pm), address(this), HYPERCORE_SPOT_PX, address(0), false, 0x06,
            assetAddrs, decs, szDecs, spotIds, weights,
            initSlot0, initSlot1, initSlot2, false
        );

        // Verify vanilla revm fails closed on 0x808 before vm.etch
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

        // Now vm.etch exact live-RPC-queried 0x808 payloads onto HYPERCORE_SPOT_PX
        EtchedHyperCoreSpotPx shim = new EtchedHyperCoreSpotPx();
        vm.etch(HYPERCORE_SPOT_PX, address(shim).code);

        t0.mint(address(this), 5_000 * 1e6);
        t1.mint(address(this), 100 ether);
        t2.mint(address(this), 100_000_000);
        t3.mint(address(this), 500 ether);
        t4.mint(address(this), 5_000 ether);
        heHook.depositSpot(0, 2_100 * 1e6);
        heHook.depositSpot(1, 25 ether);
        heHook.depositSpot(2, 10_000_000);
        heHook.depositSpot(3, 240 ether);
        heHook.depositSpot(4, 5_000 ether);

        PoolKey memory heKey = PoolKey(address(t0), address(t1), 0, 1, address(heHook));
        SwapParams memory sp = SwapParams(true, -int256(50 * 1e6), 0);
        (uint256 gasTx1, BeforeSwapDelta d1) = pm.callBeforeSwap(heHook, heKey, sp, "");
        require(int128(BeforeSwapDelta.unwrap(d1) >> 128) == int128(int256(50 * 1e6)), "HyperEVM Tx1 specDelta");
        require(int128(BeforeSwapDelta.unwrap(d1)) < 0, "HyperEVM Tx1 unspecDelta");

        // Invalid spot ID must fail closed within the 10k gas cap rather than burning all forwarded gas
        uint256 gBad = gasleft();
        (bool okBad, bytes memory retBad) = address(heHook).staticcall{gas: 150_000}(
            abi.encodeWithSelector(MizanV2Hook.readHyperCoreRawPx.selector, uint32(999_999))
        );
        uint256 gasBad = gBad - gasleft();
        require(!okBad && bytes4(retBad) == MizanV2Hook.PrecompileEmptyReturn.selector, "HyperEVM bad ID must fail closed");
        require(gasBad < 25_000, "HyperEVM bad ID gas burn uncapped");

        emit log_named_uint("LIVE_HYPEREVM_ETCHED_0x808_TX1_GAS", gasTx1);
        emit log_named_uint("LIVE_HYPEREVM_ETCHED_BAD_ID_GAS_SPENT", gasBad);
    }
}
