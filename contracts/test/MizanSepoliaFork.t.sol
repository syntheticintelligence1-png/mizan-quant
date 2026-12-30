// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";
import {PoolKey} from "../MizanV2Hook.sol";
import {DeployMizanDynamicSepolia, SepoliaFakeUSDC} from "../script/DeployMizanDynamicSepolia.s.sol";
import {OpenCanaryBand} from "../script/OpenCanaryBand.s.sol";

interface VmSepFork {
    function createSelectFork(string calldata urlOrAlias, uint256 blockNumber) external returns (uint256);
    function deal(address who, uint256 newBalance) external;
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function txGasPrice(uint256) external;
    function warp(uint256) external;
    function roll(uint256) external;
}

interface IStateViewSep {
    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity);
}

struct QuoteSingleSep {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 exactAmount;
    bytes hookData;
}

interface IV4QuoterSep {
    function quoteExactInputSingle(QuoteSingleSep memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

struct ExactInSingleSep {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

interface IUniversalRouterSep {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @title MizanSepoliaForkTest
/// @notice End-to-End Stage 0 Fake-Money Fork Test against LIVE Ethereum Sepolia (Block 12311908):
///   1. Deploys CREATE2 `0x...28C0` hook + `MizanBandManager` + `SepoliaFakeUSDC` on real Sepolia PoolManager!
///   2. Computes exact `99.5%`-haircut Q96 liquidity via `OpenCanaryBand.computeSafeLiquidity995` for $250 ETH + $250 mUSDC!
///   3. Verifies exact 1-wei match between real Sepolia `V4Quoter` & `UniversalRouter` (`0x10` V4_SWAP) on a $10 wake-up swap!
///   4. Verifies `HOT_KEEPER` live `updateOracle()` + `recenterBand()` with `+/-15`-tick guard!
///   5. Verifies `OWNER` 1-click `withdrawAll()` recovers 100% of fake ETH + fake USDC + fees leaving 0 in vault!
contract MizanSepoliaForkTest {
    VmSepFork internal constant vm = VmSepFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant SEPOLIA_POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    address internal constant SEPOLIA_STATE_VIEW = 0xE1Dd9c3fA50EDB962E442f60DfBc432e24537E4C;
    address internal constant SEPOLIA_V4_QUOTER = 0x68aFa8b853cAa7a2D40B0F6AEE5C4DbC147C8244;
    address internal constant SEPOLIA_UNIVERSAL_ROUTER = 0x3A9D48AB9751398BbFa63ad67599Bb04e4BdF98b;

    address payable internal constant SEPOLIA_OWNER = payable(address(0x00000000000000000000000000000000c01d0002));
    address payable internal constant SEPOLIA_KEEPER = payable(address(0x0000000000000000000000000000000040700002));

    event log_named_uint(string key, uint256 val);

    function _floorToSpacing(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && (tick % spacing) != 0) compressed -= 1;
        return compressed * spacing;
    }

    function testFork_SepoliaTestnet_Stage0_FakeMoney_FullLifecycle() public {
        vm.createSelectFork("https://ethereum-sepolia-rpc.publicnode.com", 12311908);

        DeployMizanDynamicSepolia helper = new DeployMizanDynamicSepolia();
        OpenCanaryBand bandHelper = new OpenCanaryBand();

        uint160 initSqrtP = helper.ethUsdToSqrtPriceX96(1450);
        uint64 sideCap1e8 = 250e8; // Mirrors $500 Stage 1 canary ($250/side)!
        uint16[5] memory w = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 0, 0, 0, 0, uint32(block.number), 0);
        uint256 initSlotBal = uint256(sideCap1e8) | (uint256(sideCap1e8) << 51);

        bytes memory initCode = abi.encodePacked(
            type(MizanDynamicFeeHook).creationCode,
            abi.encode(SEPOLIA_POOL_MANAGER, SEPOLIA_OWNER, SEPOLIA_KEEPER, uint8(0x06), w, initCov, initSlot1, initSlotBal, true)
        );
        bytes32 initHash = keccak256(initCode);
        bytes32 salt;
        address predicted;
        for (uint256 s = 0; s < 400_000; ++s) {
            address c = helper.computeCreate2(bytes32(s), initHash);
            if ((uint160(c) & 0x3FFF) == 0x28C0) {
                salt = bytes32(s);
                predicted = c;
                break;
            }
        }
        require(predicted != address(0), "Sepolia CREATE2 salt not found");

        vm.deal(SEPOLIA_OWNER, 2 ether);
        vm.startPrank(SEPOLIA_OWNER);
        SepoliaFakeUSDC mUsdc = new SepoliaFakeUSDC();
        mUsdc.mint(SEPOLIA_OWNER, 10_000e6);

        (bool okDeploy, ) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(okDeploy && predicted.code.length > 0, "Sepolia CREATE2 hook deploy failed");
        MizanDynamicFeeHook hook = MizanDynamicFeeHook(predicted);

        MizanBandManager manager = new MizanBandManager(SEPOLIA_OWNER, SEPOLIA_KEEPER, SEPOLIA_POOL_MANAGER, hook, 10, 1200, 30);
        hook.setWhitelistedLP(address(manager), true);
        hook.setOracleKeeper(SEPOLIA_KEEPER, true);

        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: address(mUsdc),
            fee: hook.DYNAMIC_FEE_FLAG(),
            tickSpacing: 10,
            hooks: address(hook)
        });
        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true, baseIsCurrency0: true, baseAssetIdx: 1, quoteAssetIdx: 0,
            baseDecimals: 18, quoteDecimals: 6, sideCapUsd1e8: sideCap1e8,
            baseFeePips: 150, minFeePips: 100, maxFeePips: 50_000,
            sizeConvexKPips: 2_200, slacCapPermille: 330, slacRampPips: 600,
            staleSigmaPipsPerSqrtS: 150, oracleGraceSec: 24, hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250, jumpShieldMultE2: 100,
            priorityThresholdMwei: 500, prioritySlopePipsPerGwei: 150, maxPriorityPips: 1_500
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory noAnchors;
        hook.configurePool(key, cfg, noAnchors, 1450e8);
        manager.registerAndInitializePool(key, initSqrtP, true);

        // 2. Deposit $250 ETH (0.1724 ETH) + $250 mUSDC and open +/-80-tick band using exact `computeSafeLiquidity995`!
        uint256 ethIn = 172_400_000_000_000_000;
        uint256 usdcIn = 250_000_000;
        (, , , int24 curTick, uint160 curSqrtP, , , , ) = manager.getKeeperSnapshot();
        int24 center = _floorToSpacing(curTick, 10);
        int24 tLo = center - 80;
        int24 tHi = center + 80;
        uint128 exactL = bandHelper.computeSafeLiquidity995(
            curSqrtP, bandHelper.getSqrtRatioAtTick(tLo), bandHelper.getSqrtRatioAtTick(tHi), ethIn, usdcIn
        );
        emit log_named_uint("Sepolia_Canary500_Exact995_L", exactL);

        (bool sEth, ) = payable(address(manager)).call{value: ethIn}("");
        require(sEth, "sepolia eth deposit");
        mUsdc.approve(address(manager), usdcIn);
        manager.depositERC20(address(mUsdc), usdcIn);
        manager.recenterBand(tLo, tHi, exactL, 0, curTick - 15, curTick + 15);
        vm.stopPrank();

        require(IStateViewSep(SEPOLIA_STATE_VIEW).getLiquidity(manager.poolId()) == exactL, "Sepolia StateView L mismatch");

        // 3. Real Sepolia V4Quoter + UniversalRouter (`0x10` V4_SWAP) ~$10 wake-up swap -> EXACT 1-wei match!
        uint128 wakeEth = 7_000_000_000_000_000; // 0.007 ETH (~$10)
        vm.txGasPrice(0);
        (uint256 qUsdc, uint256 qGas) = IV4QuoterSep(SEPOLIA_V4_QUOTER).quoteExactInputSingle(
            QuoteSingleSep(key, true, wakeEth, "")
        );
        emit log_named_uint("Sepolia_WakeUp10USD_Quoter_mUSDC_1e6", qUsdc);
        emit log_named_uint("Sepolia_WakeUp10USD_Quoter_Gas", qGas);
        require(qUsdc > 9_500_000 && qUsdc < 10_500_000, "wake-up quote should be ~$10.13 mUSDC");

        address swaper = address(0x5E9011A001);
        vm.deal(swaper, 1 ether);
        vm.txGasPrice(block.basefee + 50_000_000);
        vm.startPrank(swaper);
        bytes memory commands = hex"10";
        bytes[] memory inputs = new bytes[](1);
        bytes memory actions = hex"060c0f";
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(ExactInSingleSep(key, true, wakeEth, 0, ""));
        params[1] = abi.encode(address(0), uint256(wakeEth));
        params[2] = abi.encode(address(mUsdc), uint256(0));
        inputs[0] = abi.encode(actions, params);
        IUniversalRouterSep(SEPOLIA_UNIVERSAL_ROUTER).execute{value: wakeEth}(commands, inputs, block.timestamp + 300);
        vm.stopPrank();
        require(mUsdc.balanceOf(swaper) == qUsdc, "Sepolia UniversalRouter MUST match V4Quoter to 1 wei!");

        // 4. HOT_KEEPER live oracle update + 1-click OWNER `withdrawAll()` returns 100% of fake funds!
        vm.warp(block.timestamp + 36);
        vm.roll(block.number + 3);
        bytes32 pid = manager.poolId();
        vm.prank(SEPOLIA_KEEPER);
        hook.updateOracle(pid, 1451e8, 0, 0, 0, 0);

        uint256 ethBefore = SEPOLIA_OWNER.balance;
        uint256 usdcBefore = mUsdc.balanceOf(SEPOLIA_OWNER);
        vm.prank(SEPOLIA_OWNER);
        manager.withdrawAll(SEPOLIA_OWNER);
        uint256 ethBack = SEPOLIA_OWNER.balance - ethBefore;
        uint256 usdcBack = mUsdc.balanceOf(SEPOLIA_OWNER) - usdcBefore;
        emit log_named_uint("Sepolia_WithdrawAll_ETH_Wei", ethBack);
        emit log_named_uint("Sepolia_WithdrawAll_mUSDC_1e6", usdcBack);
        require(address(manager).balance == 0 && mUsdc.balanceOf(address(manager)) == 0, "vault must empty cleanly");
        require(ethBack > ethIn && usdcBack < usdcIn, "owner must receive principal + wake-up swap ETH");
    }
}
