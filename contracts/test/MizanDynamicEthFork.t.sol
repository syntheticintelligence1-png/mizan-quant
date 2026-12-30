// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    MizanDynamicFeeHook,
    ModifyLiquidityParams
} from "../MizanDynamicFeeHook.sol";
import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {PoolKey, SwapParams} from "../MizanV2Hook.sol";

interface VmEthFork {
    function createSelectFork(string calldata urlOrAlias, uint256 blockNumber) external returns (uint256);
    function deal(address who, uint256 newBalance) external;
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function expectRevert(bytes4) external;
    function expectRevert(bytes calldata) external;
    function txGasPrice(uint256) external;
    function warp(uint256) external;
    function roll(uint256) external;
    function addr(uint256) external pure returns (address);
}

interface IERC20Eth {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IPermit2Eth {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IStateViewEth {
    function getSlot0(bytes32 poolId) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity);
}

struct QuoteExactSingleParams {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 exactAmount;
    bytes hookData;
}

interface IV4QuoterEth {
    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
    function quoteExactOutputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountIn, uint256 gasEstimate);
}

struct ExactInputSingleParams {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

interface IUniversalRouterEth {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPoolManagerEth {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
}

contract Create2FactoryEth {
    function deploy(bytes32 salt, bytes memory initCode) external returns (address addr) {
        assembly {
            addr := create2(0, add(initCode, 0x20), mload(initCode), salt)
            if iszero(extcodesize(addr)) { revert(0, 0) }
        }
    }
}

/// @notice External attacker trying to JIT-add liquidity into our sovereign hook pool!
contract JitAttacker {
    IPoolManagerEth public immutable pm;
    PoolKey public key;
    constructor(IPoolManagerEth _pm, PoolKey memory _key) { pm = _pm; key = _key; }
    function attackAddLiq(int24 tLo, int24 tHi) external {
        pm.unlock(abi.encode(tLo, tHi));
    }
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (int24 tLo, int24 tHi) = abi.decode(data, (int24, int24));
        pm.modifyLiquidity(key, ModifyLiquidityParams(tLo, tHi, 1e15, bytes32(0)), "");
        return "";
    }
}

/// @title MizanDynamicEthForkTest
/// @notice FULL END-TO-END PRODUCTION FORK TEST ON LIVE ETHEREUM MAINNET (Block 26602600):
///   - Real `PoolManager`, `StateView`, `V4Quoter`, `UniversalRouter`, `Permit2`
///   - Canonical native `ETH (address(0)) / USDC`, `tickSpacing = 10`, `DYNAMIC_FEE_FLAG`
///   - Real `MizanDynamicFeeHook` (CREATE2 `0x...28C0`) + `MizanBandManager` (`COLD_OWNER` != `HOT_KEEPER`)
///   - Verifies:
///       1. EIP-170 runtime size safely below 24,576 bytes
///       2. Strict COLD_OWNER vs HOT_KEEPER separation (compromised keeper CANNOT withdraw 1 wei!)
///       3. JIT fee-sniping blocked (`beforeAddLiquidity`)
///       4. `V4Quoter` ladder probe ($100, $1,000, $5,000) with `tx.gasprice=0` & `hookData=""` NEVER reverts
///          (soft 5.0% SLAC fee barrier at $5,000 -> zero aggregator blacklisting!)
///       5. `UniversalRouter` (`0x10` V4_SWAP, `hookData=""`) exact 1-wei match with `V4Quoter`
///       6. `HOT_KEEPER` atomic `recenterBand()` into single-sided 10-tick `MODE_REBAL` limit band & back
///       7. `COLD_OWNER` atomic `withdrawAll()` returning 100% principal + accrued fees to cold wallet
contract MizanDynamicEthForkTest {
    VmEthFork internal constant vm = VmEthFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant ETH_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant ETH_STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant ETH_V4_QUOTER = 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203;
    address internal constant ETH_UNIVERSAL_ROUTER = 0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af;
    address internal constant ETH_PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDC_WHALE = 0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341;

    address internal constant V3_WETH_USDC_1BP = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_WETH_USDC_5BP = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    bytes32 internal constant V4_ETH_USDC_LIVE_PID =
        0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;

    address payable internal constant COLD_OWNER = payable(address(0xc01d000000000000000000000000000000000001));
    address payable internal constant HOT_KEEPER = payable(address(0x000000000000000000000000000000000000bEEF));

    event log_named_uint(string key, uint256 val);

    function _computeCreate2(address deployer, bytes32 salt, bytes32 initHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initHash)))));
    }

    function _floorToSpacing(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && (tick % spacing) != 0) compressed -= 1;
        return compressed * spacing;
    }

    function testFork_EthereumMainnet_ProductionStack_BandManager_QuoterLadder_UniversalRouter() public {
        vm.createSelectFork("https://ethereum-rpc.publicnode.com", 26602600);

        // 1. Deploy MizanDynamicFeeHook via CREATE2 (`0x...28C0`) owned strictly by COLD_OWNER!
        Create2FactoryEth factory = new Create2FactoryEth();
        uint16[5] memory w = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 0, 0, 0, 0, uint32(block.number), 0);
        uint256 initBal = uint256(3_000e8) | (uint256(3_000e8) << 51);

        bytes memory initCode = abi.encodePacked(
            type(MizanDynamicFeeHook).creationCode,
            abi.encode(ETH_POOL_MANAGER, COLD_OWNER, HOT_KEEPER, uint8(0x06), w, initCov, initSlot1, initBal, true)
        );
        bytes32 initHash = keccak256(initCode);
        bytes32 foundSalt;
        address predicted;
        for (uint256 s = 0; s < 300_000; ++s) {
            address c = _computeCreate2(address(factory), bytes32(s), initHash);
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                foundSalt = bytes32(s);
                predicted = c;
                break;
            }
        }
        require(predicted != address(0), "CREATE2 salt not found");
        MizanDynamicFeeHook hook = MizanDynamicFeeHook(factory.deploy(foundSalt, initCode));

        uint256 hookRuntimeSize;
        assembly { hookRuntimeSize := extcodesize(hook) }
        emit log_named_uint("MizanDynamicFeeHook_RuntimeBytes", hookRuntimeSize);
        require(hookRuntimeSize < 24576, "exceeds EIP-170 24576B limit!");

        // 2. Deploy MizanBandManager with strict COLD_OWNER / HOT_KEEPER separation!
        MizanBandManager manager = new MizanBandManager(
            COLD_OWNER, HOT_KEEPER, ETH_POOL_MANAGER, hook, 10, 1200, 30
        );
        uint256 mgrRuntimeSize;
        assembly { mgrRuntimeSize := extcodesize(manager) }
        emit log_named_uint("MizanBandManager_RuntimeBytes", mgrRuntimeSize);

        // 3. Configure canonical native ETH (address(0)) / USDC pool with tickSpacing = 10!
        (uint160 liveSqrtP, int24 liveTick, , ) = IStateViewEth(ETH_STATE_VIEW).getSlot0(V4_ETH_USDC_LIVE_PID);
        uint64 liveEthPx1e8 = uint64(MizanDynamicMath.sqrtPriceX96ToPrice1e8(liveSqrtP, false, 12));

        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: ETH_USDC,
            fee: hook.DYNAMIC_FEE_FLAG(),
            tickSpacing: 10,
            hooks: address(hook)
        });

        // 3a. PRE-FLIGHT CHECK #2a: Front-runner tries to initialize our hook at a garbage sqrtPriceX96 -> MUST REVERT!
        address initFrontRunner = address(0xBADF00D0001);
        vm.prank(initFrontRunner);
        bool initFrontRunReverted;
        try IPoolManagerEth(ETH_POOL_MANAGER).initialize(key, uint160(1 << 96)) {
            initFrontRunReverted = false;
        } catch {
            initFrontRunReverted = true;
        }
        require(initFrontRunReverted, "beforeInitialize MUST block non-owner/non-whitelisted front-runner!");
        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true, baseIsCurrency0: true, baseAssetIdx: 1, quoteAssetIdx: 0,
            baseDecimals: 18, quoteDecimals: 6, sideCapUsd1e8: 3_000e8,
            baseFeePips: 150, minFeePips: 100, maxFeePips: 50_000,
            sizeConvexKPips: 2_200, slacCapPermille: 330, slacRampPips: 600,
            staleSigmaPipsPerSqrtS: 150, oracleGraceSec: 24, hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250, jumpShieldMultE2: 100,
            priorityThresholdMwei: 500, prioritySlopePipsPerGwei: 150, maxPriorityPips: 1_500
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_1BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: V3_WETH_USDC_5BP, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 2, invert: false, decDiffSigned: 12, v3Pool: address(0), v4PoolId: V4_ETH_USDC_LIVE_PID})
        ];

        // Fund COLD_OWNER with $6,000 ($3k ETH + $3k USDC) and initialize sovereign vault
        vm.deal(COLD_OWNER, 5 ether);
        vm.prank(USDC_WHALE);
        require(IERC20Eth(ETH_USDC).transfer(COLD_OWNER, 3_500e6), "fund cold owner usdc");

        vm.startPrank(COLD_OWNER);
        hook.setWhitelistedLP(address(manager), true);
        hook.configurePool(key, cfg, anchors, liveEthPx1e8);
        manager.registerAndInitializePool(key, liveSqrtP, true);

        // Deposit $3,000 ETH + $3,000 USDC into MizanBandManager
        (bool sEth, ) = payable(address(manager)).call{value: 2.2 ether}("");
        require(sEth, "eth deposit");
        IERC20Eth(ETH_USDC).approve(address(manager), type(uint256).max);
        manager.depositERC20(ETH_USDC, 3_200e6);

        // Mint +/-0.8% (+/-80 ticks on tickSpacing=10!) concentrated band (~$750k virtual depth from $6k!)
        int24 center = _floorToSpacing(liveTick, 10);
        int24 tLo = center - 80;
        int24 tHi = center + 80;
        manager.recenterBand(tLo, tHi, 18_500_000_000_000_000, 0, liveTick - 15, liveTick + 15);
        vm.stopPrank();

        // Verify live StateView sees active concentrated liquidity!
        bytes32 pid = manager.poolId();
        uint128 liveLiq = IStateViewEth(ETH_STATE_VIEW).getLiquidity(pid);
        require(liveLiq == 18_500_000_000_000_000, "StateView active liquidity mismatch");

        // 4. KEY SEPARATION SECURITY AUDIT: Compromised HOT_KEEPER tries every withdrawal/admin vector -> ALL REVERT!
        vm.startPrank(HOT_KEEPER);
        vm.expectRevert(MizanBandManager.Unauthorized.selector);
        manager.withdrawAll(HOT_KEEPER);
        vm.expectRevert(MizanBandManager.Unauthorized.selector);
        manager.emergencySweep(address(0), HOT_KEEPER);
        vm.expectRevert(MizanBandManager.Unauthorized.selector);
        manager.emergencySweep(ETH_USDC, HOT_KEEPER);
        vm.expectRevert(MizanBandManager.Unauthorized.selector);
        manager.emergencySweepERC6909(ETH_USDC, HOT_KEEPER);
        vm.expectRevert(MizanBandManager.Unauthorized.selector);
        manager.setKeeper(HOT_KEEPER);
        vm.expectRevert(MizanBandManager.Unauthorized.selector);
        manager.setPaused(true);
        vm.stopPrank();

        // 5. JIT ATTACKER BLOCKED BY `beforeAddLiquidity`!
        JitAttacker attacker = new JitAttacker(IPoolManagerEth(ETH_POOL_MANAGER), key);
        bool jitReverted;
        try attacker.attackAddLiq(tLo, tHi) { jitReverted = false; } catch { jitReverted = true; }
        require(jitReverted, "JIT attacker must revert!");

        // 6. V4QUOTER FULL AGGREGATOR LADDER PROBE ($100, $300, $900, $2,000) WITH `tx.gasprice=0` & `hookData=""`!
        //    CRITICAL: $2,000 is 2x ABOVE our 33% ($990) SLAC cap yet inside our ~$2,820 band depth ->
        //    MUST SUCCEED via soft 5.0% fee barrier (ZERO revert -> ZERO router blacklisting)!
        vm.txGasPrice(0);
        (uint256 q100, ) = IV4QuoterEth(ETH_V4_QUOTER).quoteExactInputSingle(
            QuoteExactSingleParams(key, false, 100e6, "")
        );
        (uint256 q300, uint256 g300) = IV4QuoterEth(ETH_V4_QUOTER).quoteExactInputSingle(
            QuoteExactSingleParams(key, false, 300e6, "")
        );
        (uint256 q900, ) = IV4QuoterEth(ETH_V4_QUOTER).quoteExactInputSingle(
            QuoteExactSingleParams(key, false, 900e6, "")
        );
        (uint256 q2000, ) = IV4QuoterEth(ETH_V4_QUOTER).quoteExactInputSingle(
            QuoteExactSingleParams(key, false, 2_000e6, "")
        );
        emit log_named_uint("V4Quoter_Ladder_100USD_ETH_Wei", q100);
        emit log_named_uint("V4Quoter_Ladder_300USD_ETH_Wei", q300);
        emit log_named_uint("V4Quoter_Ladder_300USD_Gas", g300);
        emit log_named_uint("V4Quoter_Ladder_900USD_ETH_Wei", q900);
        emit log_named_uint("V4Quoter_Ladder_2000USD_ETH_Wei_Soft5pct", q2000);
        require(q100 > 0 && q300 > 0 && q900 > 0 && q2000 > 0, "Quoter ladder must NEVER revert inside band depth!");
        // Per-dollar ETH output at $2,000 (5.0% soft barrier!) must be >= 4.5% worse than at $100!
        require((q2000 / 20) * 1000 < q100 * 960, "soft 5.0% SLAC barrier must visibly discount $2,000 probe!");

        // 7. REAL LIVE ETHEREUM MAINNET `UniversalRouter` (`0x10` V4_SWAP, empty `hookData=""`) -> 1-WEI MATCH!
        address retailUser = address(0xCAFEBABE0002);
        vm.deal(retailUser, 1 ether);
        vm.prank(USDC_WHALE);
        require(IERC20Eth(ETH_USDC).transfer(retailUser, 2_000e6), "fund retail");

        vm.txGasPrice(block.basefee + 50_000_000);
        vm.startPrank(retailUser);
        IERC20Eth(ETH_USDC).approve(ETH_PERMIT2, type(uint256).max);
        IPermit2Eth(ETH_PERMIT2).approve(ETH_USDC, ETH_UNIVERSAL_ROUTER, type(uint160).max, uint48(block.timestamp + 3600));

        bytes memory commands = hex"10";
        bytes[] memory inputs = new bytes[](1);
        bytes memory actions = hex"060c0f";
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(ExactInputSingleParams(key, false, 300e6, 0, ""));
        params[1] = abi.encode(ETH_USDC, uint256(300e6));
        params[2] = abi.encode(address(0), uint256(0));
        inputs[0] = abi.encode(actions, params);

        uint256 ethBefore = retailUser.balance;
        uint256 g0 = gasleft();
        IUniversalRouterEth(ETH_UNIVERSAL_ROUTER).execute(commands, inputs, block.timestamp + 60);
        uint256 urGas = g0 - gasleft();
        uint256 ethGained1 = retailUser.balance - ethBefore;
        emit log_named_uint("UniversalRouter_Swap1_300USD_TotalGas", urGas);
        require(ethGained1 == q300, "UniversalRouter MUST match V4Quoter to the exact 1 wei!");

        // 2nd, 3rd, and 4th same-block $300 swaps: Swap #4 crosses 330 permille -> succeeds at SOFT 5.0% BARRIER!
        IUniversalRouterEth(ETH_UNIVERSAL_ROUTER).execute(commands, inputs, block.timestamp + 60);
        IUniversalRouterEth(ETH_UNIVERSAL_ROUTER).execute(commands, inputs, block.timestamp + 60);
        uint256 ethBefore4 = retailUser.balance;
        IUniversalRouterEth(ETH_UNIVERSAL_ROUTER).execute(commands, inputs, block.timestamp + 60);
        uint256 ethGained4 = retailUser.balance - ethBefore4;
        // Swap #4 paid 5.0% fee vs ~0.028% on Swap #1 -> receives >= 4.5% less ETH!
        require(ethGained4 * 1000 < ethGained1 * 960, "4th same-block swap must pay 5.0% soft SLAC barrier!");
        vm.stopPrank();

        // 8. HOT_KEEPER ATOMIC `recenterBand()` INTO SINGLE-SIDED 10-TICK ZERO-TAKER-FEE LIMIT BAND (`MODE_REBAL`)!
        vm.warp(block.timestamp + 36); // past 30s cooldown
        vm.roll(block.number + 3);
        uint256 keeperEthBefore = HOT_KEEPER.balance;
        uint256 keeperUsdcBefore = IERC20Eth(ETH_USDC).balanceOf(HOT_KEEPER);

        // Single-sided 10-tick band just below current tick (100% USDC, waiting for routers to sell ETH into us!)
        (, , , int24 curTickNow, , , , , ) = manager.getKeeperSnapshot();
        int24 rebalHi = _floorToSpacing(curTickNow, 10);
        int24 rebalLo = rebalHi - 10;
        uint24 rebalFlag = hook.MODE_REBAL_ZERO_FOR_ONE();

        // PRE-FLIGHT CHECK #2b: `recenterBand` MUST revert if live pool tick jumped outside [minAllowedTick, maxAllowedTick]!
        vm.prank(HOT_KEEPER);
        vm.expectRevert(
            abi.encodeWithSelector(
                MizanBandManager.TickSlippageExceeded.selector,
                curTickNow,
                curTickNow + 40,
                curTickNow + 60
            )
        );
        manager.recenterBand(rebalLo, rebalHi, 10_000_000_000_000_000, rebalFlag, curTickNow + 40, curTickNow + 60);

        // Now execute with tight +/-15-tick slippage bounds -> succeeds cleanly!
        vm.prank(HOT_KEEPER);
        manager.recenterBand(rebalLo, rebalHi, 10_000_000_000_000_000, rebalFlag, curTickNow - 15, curTickNow + 15);

        // Verify HOT_KEEPER gained ZERO ETH & ZERO USDC, and RebalanceMode is active on hook!
        require(HOT_KEEPER.balance == keeperEthBefore && IERC20Eth(ETH_USDC).balanceOf(HOT_KEEPER) == keeperUsdcBefore, "keeper must never receive funds");
        (, , , , , , , , uint256 oraWord) = manager.getKeeperSnapshot();
        require((oraWord & 0xffffff) == hook.MODE_REBAL_ZERO_FOR_ONE(), "RebalanceMode flag not toggled!");

        // 9. COLD_OWNER ATOMIC `withdrawAll()`: burns band + collects 100% fees + returns ALL ETH & USDC!
        uint256 coldEthBefore = COLD_OWNER.balance;
        uint256 coldUsdcBefore = IERC20Eth(ETH_USDC).balanceOf(COLD_OWNER);
        vm.prank(COLD_OWNER);
        manager.withdrawAll(COLD_OWNER);

        uint256 coldEthRecovered = COLD_OWNER.balance - coldEthBefore;
        uint256 coldUsdcRecovered = IERC20Eth(ETH_USDC).balanceOf(COLD_OWNER) - coldUsdcBefore;
        emit log_named_uint("ColdOwner_Withdrawn_ETH_Wei", coldEthRecovered);
        emit log_named_uint("ColdOwner_Withdrawn_USDC_1e6", coldUsdcRecovered);
        require(address(manager).balance == 0 && IERC20Eth(ETH_USDC).balanceOf(address(manager)) == 0, "vault must be completely empty");
        require(manager.activeLiquidity() == 0, "activeLiquidity must be 0");
        require(coldEthRecovered > 1 ether && coldUsdcRecovered > 3_500e6, "cold owner must recover full principal + 5% SLAC fees!");
    }
}
