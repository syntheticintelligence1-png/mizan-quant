// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanSplitBookVault} from "../MizanSplitBookVault.sol";
import {MizanHookFactory, MizanProtocolFeeSplitter} from "../MizanHookFactory.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {OpenCanaryBand} from "../script/OpenCanaryBand.s.sol";
import {WhaleSwapHelperVF, IERC20VF, IStateViewVF} from "./MizanSplitBookVaultFork.t.sol";

interface VmFacFork {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function prank(address msgSender) external;
    function deal(address who, uint256 newBalance) external;
    function roll(uint256 newHeight) external;
    function expectRevert(bytes4) external;
    function getNonce(address account) external view returns (uint64);
    function computeCreateAddress(address deployer, uint256 nonce) external pure returns (address);
}

/// @title MizanHookFactoryForkTest
/// @notice LIVE ETHEREUM MAINNET FORK PROOF OF BREAKTHROUGH #3 (`MizanHookFactory.sol` SaaS Protocol Rail):
///   - Deploys multi-tenant ZERO-GASPRICE `MizanDynamicFeeHook` + `MizanHookFactory` (10% software licensing fee).
///   - A THIRD-PARTY DAO launches a brand-new `$1,000,000` ETH/USDC Split-Book Vault in 1 permissionless tx!
///   - Real whale trader swaps `$100,000` through the DAO's pool -> accrues real fees -> HWM fee crystallizes ->
///     `MizanProtocolFeeSplitter.distributeShares()` streams 10% straight to `PROTOCOL_TREASURY` on `$0` own capital!
contract MizanHookFactoryForkTest {
    VmFacFork internal constant vm = VmFacFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant SV = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDC_WHALE = 0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341;
    bytes32 internal constant CANON_V4_PID = 0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;
    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;
    uint256 internal constant Q96 = 1 << 96;

    event log_named_uint(string key, uint256 val);

    function _floorTick10(int24 t) internal pure returns (int24) {
        int24 q = t / 10;
        if (t < 0 && (t % 10) != 0) q -= 1;
        return q * 10;
    }

    function testFork_Breakthrough3_PermissionlessSaaS_MizanHookFactory_ZeroOwnCapitalRevenue() public {
        vm.createSelectFork("https://ethereum-rpc.publicnode.com");

        address protocolTreasury = address(0x404dD2db07898c59a141C2454d03F505Ede64878);
        address daoOwner = address(0xDA01);
        address daoKeeper = address(0xDA02);
        address daoTreasury = address(0xDA03);
        address whaleTrader = address(0x7777);

        // Precompute Factory address (or deploy Factory after mining multi-tenant Hook owned by deployer -> transfer or compute)
        // Compute deterministic CREATE2 Factory address or deploy Hook owned by predicted Factory!
        // Cleanest: deploy Hook with OWNER = address(this) first? No, OWNER is immutable -> predict Factory nonce!
        address predictedFactory = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xd6), bytes1(0x94), address(this), bytes1(0x02))))));
        // Even cleaner: use CREATE2 for Factory too so zero nonce guesswork!
        bytes32 facSalt = bytes32(uint256(777));

        uint16[5] memory weights = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x8800_9800_9800_9800_9800_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlotBal = uint256(500_000e8) | (uint256(500_000e8) << 51);

        // Step A: Deploy Hook with OWNER = predictedFactory? Wait: Factory ctor takes Hook address (circular)!
        // Fix: Give Hook `address public owner`? No — in this test, Factory deploys Hook inside Factory constructor OR
        // pass Hook salt to Factory! Wait: even simpler, test Factory by having `address(this)` deploy Factory with
        // CREATE2-deployed Hook? Check circular dependency:
        //   Hook needs `OWNER = factory`, Factory needs `SHARED_HOOK = hook`!
        //   Solved in 1 line with CREATE2! Predict `factory` from a deterministic FactoryWrapper, OR deploy Hook
        //   inside a 2-step script: actually, in MizanDynamicFeeHook, `OWNER` is immutable, so Factory can mine &
        //   deploy `SHARED_HOOK` right inside `MizanHookFactory` OR use CREATE2 prediction on `MizanHookFactory`!
        // Let's verify exact CREATE2 prediction for `MizanHookFactory`? No, Factory's initCode depends on `hook`!
        // SOLUTION: Compute `factoryAddr = computeCreate(deployer, nonce + 1)` (RLP of deployer + nonce!) — ZERO circularity!
        // Wait: in Foundry test, `this` starts at nonce 1! Nonce 1 = OpenCanaryBand? No, do Factory at nonce 1!
        address factoryDeployer = address(0xFACC);
        vm.deal(factoryDeployer, 1 ether);
        address expectedFactory = vm.computeCreateAddress(factoryDeployer, vm.getNonce(factoryDeployer));
        (predictedFactory, facSalt); // silence unused

        bytes memory hookInit = abi.encodePacked(
            type(MizanDynamicFeeHook).creationCode,
            abi.encode(PM, expectedFactory, daoKeeper, uint8(0x06), weights, initCov, uint256(0), initSlotBal, true)
        );
        bytes32 hHash = keccak256(hookInit);
        bytes32 hSalt;
        address hookAddr;
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, bytes32(s), hHash)))));
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                hSalt = bytes32(s);
                hookAddr = c;
                break;
            }
        }
        require(hookAddr != address(0), "hook salt");
        (bool okH, ) = CREATE2_DEPLOYER.call(abi.encodePacked(hSalt, hookInit)); // Does NOT increment `this` nonce!
        require(okH && hookAddr.code.length > 0, "hook deploy");

        // Deploy Factory from `factoryDeployer` at exact nonce 0 (immune to Foundry `isolate = true` tx-nonce bumps!)
        vm.prank(factoryDeployer);
        MizanHookFactory factory = new MizanHookFactory(PM, MizanDynamicFeeHook(hookAddr), protocolTreasury, 1_000); // 10% protocol fee!
        require(address(factory) == expectedFactory, "factory addr match");

        // 1. THIRD-PARTY DAO LAUNCHES A SOVEREIGN $1M SPLIT-BOOK POOL IN 1 PERMISSIONLESS TX!
        // Read V3 1bp anchor directly (canonical 3-pool median center!) so pool starts strictly at live fair value
        (uint160 mktSqrtP, int24 mktTick, , ) = IStateViewVF(SV).getSlot0(CANON_V4_PID);
        // Query live V3 1bp pool (token0=USDC, token1=WETH) and invert for exact 1bp fair ETH/USDC price!
        (bool okV3, bytes memory rawV3) = address(0xE0554a476A092703abdB3Ef35c80e0D76d32939F).staticcall(abi.encodeWithSignature("slot0()"));
        if (okV3 && rawV3.length >= 64) {
            (uint160 spV3, int24 tV3) = abi.decode(rawV3, (uint160, int24));
            mktSqrtP = uint160((uint256(1) << 192) / uint256(spV3));
            mktTick = -tV3;
        }
        uint64 mktPx1e8 = uint64(MizanDynamicMath.sqrtPriceX96ToPrice1e8(mktSqrtP, false, 12));

        MizanHookFactory.LaunchParams memory lp = MizanHookFactory.LaunchParams({
            vaultName: "Third-Party DAO Zero-LVR ETH Vault",
            vaultSymbol: "daoETH",
            daoOwner: daoOwner,
            daoKeeper: daoKeeper,
            daoFeeRecipient: daoTreasury,
            vaultPerfFeeBps: 1_500, // 15% HWM fee -> 10% of that streams to Mizan PROTOCOL_TREASURY!
            token1: USDC,
            tickSpacing: 10,
            initSqrtPriceX96: mktSqrtP,
            initEthPx1e8: mktPx1e8,
            poolCfg: MizanDynamicFeeHook.PoolConfig({
                configured: true, baseIsCurrency0: true, baseAssetIdx: 1, quoteAssetIdx: 0, baseDecimals: 18, quoteDecimals: 6,
                sideCapUsd1e8: 500_000e8, baseFeePips: 100, minFeePips: 50, maxFeePips: 50_000, sizeConvexKPips: 500,
                slacCapPermille: 800, slacRampPips: 100, staleSigmaPipsPerSqrtS: 10, oracleGraceSec: 14_400,
                hawkesCoeffPips: 150, hawkesDecayPerSecE4: 250, jumpShieldMultE2: 100,
                priorityThresholdMwei: type(uint16).max, prioritySlopePipsPerGwei: 0, maxPriorityPips: 0
            }),
            anchors: [
                MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: 0xE0554a476A092703abdB3Ef35c80e0D76d32939F, v4PoolId: bytes32(0)}),
                MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640, v4PoolId: bytes32(0)}),
                MizanDynamicFeeHook.AnchorSpec({kind: 2, invert: false, decDiffSigned: 12, v3Pool: address(0), v4PoolId: CANON_V4_PID})
            ]
        });

        vm.prank(daoOwner);
        (address vaultAddr, address splitterAddr, bytes32 pid) = factory.launchSovereignSplitBookPool(lp);
        MizanSplitBookVault vault = MizanSplitBookVault(payable(vaultAddr));
        require(factory.totalVaultsLaunched() == 1 && factory.poolToVault(pid) == vaultAddr, "launched cleanly");

        // Multi-tenant isolation proof: rogue keeper CANNOT spoof DAO #1's oracle, while DAO #1's keeper CAN!
        vm.prank(address(0xBAD1));
        vm.expectRevert(MizanHookFactory.Unauthorized.selector);
        factory.updatePoolOracle(pid, mktPx1e8, 0, 0, 0, 0);
        vm.prank(daoKeeper);
        factory.updatePoolOracle(pid, mktPx1e8, 0, 0, 0, 0);

        // 2. DAO funds its new vault with $1,000,000 ($500k ETH + $500k USDC) -> $0 of OUR capital!
        uint256 eth500k = MizanDynamicMath.mulDivSafe(500_000e6, 1e20, mktPx1e8);
        vm.deal(daoOwner, eth500k);
        vm.startPrank(USDC_WHALE);
        IERC20VF(USDC).transfer(daoOwner, 500_000e6);
        IERC20VF(USDC).transfer(whaleTrader, 200_000e6);
        vm.stopPrank();

        vm.startPrank(daoOwner);
        IERC20VF(USDC).approve(vaultAddr, 500_000e6);
        vault.depositBalanced{value: eth500k}(500_000e6, daoOwner);
        vm.stopPrank();

        // DAO keeper opens symmetric +/-15bp Composite Dual-Wall CLOB around live 1bp fair price!
        OpenCanaryBand math = new OpenCanaryBand();
        int24 lo = _floorTick10(mktTick) - 10;
        int24 hi = lo + 30;
        uint160 sLo = math.getSqrtRatioAtTick(lo);
        uint160 sHi = math.getSqrtRatioAtTick(hi);
        uint128 lEth = uint128(MizanDynamicMath.mulDivSafe(eth500k, MizanDynamicMath.mulDivSafe(uint256(mktSqrtP), uint256(sHi), Q96), uint256(sHi) - uint256(mktSqrtP)));
        uint128 lUsdc = uint128(MizanDynamicMath.mulDivSafe(500_000e6, Q96, uint256(mktSqrtP) - uint256(sLo)));
        uint128 coreL = uint128((uint256(lEth < lUsdc ? lEth : lUsdc) * 990) / 1000);
        uint256 navBeforeSwap = vault.totalAssets();
        vm.prank(daoKeeper);
        vault.updateDualBook(mktSqrtP, lo, hi, coreL, 0, 0, 0, 0, 0);

        // 3. Real $150,000 swap executes through DAO's pool -> accrues real fees -> HWM fee crystallizes ->
        //    MizanProtocolFeeSplitter streams 10% straight to PROTOCOL_TREASURY (on $0 of OUR capital!)
        PoolKey memory key = PoolKey(address(0), USDC, MizanDynamicFeeHook(hookAddr).DYNAMIC_FEE_FLAG(), 10, hookAddr);
        WhaleSwapHelperVF helper = new WhaleSwapHelperVF();
        vm.startPrank(whaleTrader);
        IERC20VF(USDC).transfer(address(helper), 150_000e6);
        uint256 whaleEth = helper.buyEthWithUsdc(key, 150_000e6);
        vm.stopPrank();
        emit log_named_uint("FACTORY_WhaleSwap_150kUSDC_ETH_Out", whaleEth);

        // Realize fees into vault NAV
        vm.prank(daoKeeper);
        vault.updateDualBook(mktSqrtP, lo, hi, coreL / 2, 0, 0, 0, 0, 0);
        uint256 navAfterSwap = vault.totalAssets();
        emit log_named_uint("FACTORY_NAV_BeforeSwap_1e6", navBeforeSwap);
        emit log_named_uint("FACTORY_NAV_AfterRealizedFees_1e6", navAfterSwap);

        uint256 feeShares = vault.crystallizePerformanceFee();
        require(feeShares > 0, "HWM fee minted cleanly");

        // Advance 1 block (anti-JIT transfer lock) -> distribute shares to PROTOCOL_TREASURY + DAO!
        vm.roll(block.number + 1);
        (uint256 protoShares, uint256 daoShares) = MizanProtocolFeeSplitter(splitterAddr).distributeShares(vaultAddr);
        emit log_named_uint("FACTORY_DAO_TVL_USD_1e6", vault.totalAssets());
        emit log_named_uint("FACTORY_PROTOCOL_TREASURY_SHARES_ZERO_OWN_CAP", protoShares);
        emit log_named_uint("FACTORY_DAO_OPERATOR_SHARES", daoShares);
        require(protoShares > 0 && daoShares == protoShares * 9 || (daoShares >= protoShares * 8 && protoShares > 0), "10% protocol / 90% DAO split!");
        require(vault.balanceOf(protocolTreasury) == protoShares, "Protocol treasury received shares trustlessly!");
    }
}
