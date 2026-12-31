// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    MizanOmnibusV3Hook,
    IPoolManagerV3H,
    PoolKey,
    SwapParams
} from "../MizanOmnibusV3Hook.sol";
import {
    MizanCloneFactory,
    MizanPOLTaxDiversionSplitter
} from "../MizanCloneFactory.sol";
import {MizanAlphaVaultV2} from "../MizanAlphaVaultV2.sol";

interface VmBase {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function prank(address msgSender) external;
    function deal(address who, uint256 newBalance) external;
    function txGasPrice(uint256) external;
    function warp(uint256) external;
    function expectRevert() external;
    function expectRevert(bytes4 selector) external;
    function expectRevert(bytes calldata revertData) external;
    function expectPartialRevert(bytes4 selector) external;
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
    function store(address target, bytes32 slot, bytes32 value) external;
    function load(address target, bytes32 slot) external view returns (bytes32);
}

interface IERC20Base {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IWETHBase is IERC20Base {
    function deposit() external payable;
}

interface IStateViewBase {
    function getLiquidity(bytes32 poolId) external view returns (uint128);
    function getSlot0(bytes32 poolId)
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

struct QuoteSingleBase {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 exactAmount;
    bytes hookData;
}

interface IV4QuoterBase {
    function quoteExactInputSingle(QuoteSingleBase memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
    function quoteExactOutputSingle(QuoteSingleBase memory params)
        external
        returns (uint256 amountIn, uint256 gasEstimate);
}

contract BaseVanillaSwapper {
    address internal constant PM = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    uint160 internal constant MIN_SQRT_PLUS_1 = 4295128740;
    uint160 internal constant MAX_SQRT_MINUS_1 = 1461446703485210103287273052203988822378723970341;

    receive() external payable {}

    function swapExactIn(PoolKey memory key, bool zeroForOne, uint128 amtIn)
        external
        payable
        returns (uint256 amtOut)
    {
        bytes memory res =
            IPoolManagerV3H(PM).unlock(abi.encode(uint8(1), key, zeroForOne, -int256(uint256(amtIn)), msg.sender, address(0)));
        amtOut = abi.decode(res, (uint256));
    }

    function swapExactOut(PoolKey memory key, bool zeroForOne, uint128 amtOutDesired)
        external
        payable
        returns (uint256 amtIn)
    {
        bytes memory res =
            IPoolManagerV3H(PM).unlock(abi.encode(uint8(1), key, zeroForOne, int256(uint256(amtOutDesired)), msg.sender, address(0)));
        amtIn = abi.decode(res, (uint256));
    }

    function probeBeforeSwap(address hookAddr, PoolKey memory key, SwapParams memory sp)
        external
        returns (bytes4 sel, int256 bsDelta, uint24 feeFlag)
    {
        bytes memory res = IPoolManagerV3H(PM).unlock(
            abi.encode(uint8(99), key, sp.zeroForOne, sp.amountSpecified, address(uint160(sp.sqrtPriceLimitX96)), hookAddr)
        );
        (sel, bsDelta, feeFlag) = abi.decode(res, (bytes4, int256, uint24));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == PM, "only PM");
        (uint8 mode, PoolKey memory key, bool zfo, int256 amtSpec, address callerOrLim, address hookAddr) =
            abi.decode(data, (uint8, PoolKey, bool, int256, address, address));
        if (mode == 99) {
            VmBase(address(uint160(uint256(keccak256("hevm cheat code"))))).prank(PM);
            (bytes4 sel, int256 bsDelta, uint24 feeFlag) = MizanOmnibusV3Hook(payable(hookAddr)).beforeSwap(
                address(this), key, SwapParams(zfo, amtSpec, uint160(callerOrLim)), ""
            );
            return abi.encode(sel, bsDelta, feeFlag);
        }
        address caller = callerOrLim;
        uint160 lim = zfo ? MIN_SQRT_PLUS_1 : MAX_SQRT_MINUS_1;
        int256 sd = IPoolManagerV3H(PM).swap(key, SwapParams(zfo, amtSpec, lim), "");
        int128 d0 = int128(sd >> 128);
        int128 d1 = int128(sd);
        uint256 outOrIn;
        if (d0 < 0) {
            uint256 owe = uint256(int256(-d0));
            if (amtSpec > 0) outOrIn = owe;
            if (key.currency0 == address(0)) IPoolManagerV3H(PM).settle{value: owe}();
            else {
                IPoolManagerV3H(PM).sync(key.currency0);
                require(IERC20Base(key.currency0).transfer(PM, owe), "t0");
                IPoolManagerV3H(PM).settle();
            }
        } else if (d0 > 0) {
            uint256 got = uint256(int256(d0));
            if (amtSpec < 0) outOrIn = got;
            IPoolManagerV3H(PM).take(key.currency0, caller, got);
        }
        if (d1 < 0) {
            uint256 owe = uint256(int256(-d1));
            if (amtSpec > 0) outOrIn = owe;
            if (key.currency1 == address(0)) IPoolManagerV3H(PM).settle{value: owe}();
            else {
                IPoolManagerV3H(PM).sync(key.currency1);
                require(IERC20Base(key.currency1).transfer(PM, owe), "t1");
                IPoolManagerV3H(PM).settle();
            }
        } else if (d1 > 0) {
            uint256 got = uint256(int256(d1));
            if (amtSpec < 0) outOrIn = got;
            IPoolManagerV3H(PM).take(key.currency1, caller, got);
        }
        return abi.encode(outOrIn);
    }
}

/// @title MizanOmnibusV3BaseForkTest
/// @notice Full Base Mainnet (chainId = 8453) fork verification suite for MizanOmnibusV3Hook + MizanCloneFactory.
contract MizanOmnibusV3BaseForkTest {
    VmBase internal constant vm = VmBase(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM               = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant SV               = 0xA3c0c9b65baD0b08107Aa264b0f3dB444b867A71;
    address internal constant QUOTER           = 0x0d5e0F971ED27FBfF6c2837bf31316121532048D;

    // Approved Pure-Spot Base Tokens
    address internal constant BASE_WETH  = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC  = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_EURC  = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address internal constant BASE_PAXG  = 0xe904AEA5E1b110c9174728fA2efFc8aeD19E98Ef;
    address internal constant BASE_TAO   = 0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67;
    address internal constant BASE_AERO  = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address internal constant BASE_UNI   = 0xc3De830EA07524a0761646a6a4e4be0e114a3C83;
    address internal constant BASE_NOICE = 0x9Cb41FD9dC6891BAe8187029461bfAADF6CC0C69;

    // Hard-Forbidden / Excluded Base Tokens
    address internal constant BASE_AAVE   = 0x63706e401c06ac8513145b7687A14804d17f814b;
    address internal constant BASE_MORPHO = 0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842;
    address internal constant BASE_CBETH  = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant BASE_WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address internal constant BASE_VVV    = 0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf;

    // Verified Live Base Anchor Pools
    address internal constant V3_TAO_WETH_30BP   = 0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A;
    address internal constant AERO_TAO_USDC_80BP = 0x0b4bdb67D9E755bD8d15328ef809Edf03C28aDB8;
    address internal constant V3_AERO_WETH_30BP  = 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf;
    address internal constant V3_UNI_WETH_30BP   = 0xBa4325479cC8BE38255a0F5212dB672C134b1D78;
    address internal constant V3_NOICE_WETH_100BP = 0xeFF7f8Fe083d7a446717B992bf84391253e54789;
    address internal constant V3_EURC_USDC_5BP   = 0x7279c08A36333e12c3Fc81747963264c100D66fB;
    address internal constant PCS_PAXG_USDC_5BP  = 0x57Db0333fD91E67ebE9B8B21919024f3a297cc2c;
    address internal constant V3_WETH_USDC_5BP   = 0xd0b53D9277642d899DF5C87A3966A349A798F224;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;

    MizanOmnibusV3Hook internal hook;
    BaseVanillaSwapper internal swapper;
    address internal owner;
    address internal keeper;
    PoolKey internal kTaoWeth;

    function _deployHook(address _owner, address _keeper) internal returns (MizanOmnibusV3Hook h) {
        bytes memory initCode = abi.encodePacked(type(MizanOmnibusV3Hook).creationCode, abi.encode(PM, _owner, _keeper));
        bytes32 initHash = keccak256(initCode);
        bytes32 salt;
        address predicted;
        for (uint256 i = 0; i < 400_000; i++) {
            salt = bytes32(i);
            predicted =
                address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initHash)))));
            if ((uint160(predicted) & ALL_HOOK_MASK) == REQUIRED_MASK) break;
        }
        require((uint160(predicted) & ALL_HOOK_MASK) == REQUIRED_MASK, "CREATE2 salt not found");
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok && predicted.code.length > 0, "CREATE2 deploy failed");
        h = MizanOmnibusV3Hook(payable(predicted));
    }

    function _makeCfg(
        bool v3Invert,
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
    ) internal pure returns (MizanOmnibusV3Hook.OmnibusV3Config memory) {
        return MizanOmnibusV3Hook.OmnibusV3Config({
            active: true,
            v3Invert: v3Invert,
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

    function setUp() public {
        if (block.chainid != 8453) {
            vm.createSelectFork("https://base-rpc.publicnode.com");
        }
        require(block.chainid == 8453, "Must execute on Base Mainnet fork (chainId=8453)");

        owner = address(0x1111);
        keeper = address(0x2222);
        hook = _deployHook(owner, keeper);
        swapper = new BaseVanillaSwapper();

        // Seed owner with WETH, USDC, EURC cleanly from live Base pools
        vm.deal(owner, 25 ether);
        vm.prank(V3_WETH_USDC_5BP);
        IERC20Base(BASE_USDC).transfer(owner, 200_000e6);
        vm.prank(V3_EURC_USDC_5BP);
        IERC20Base(BASE_EURC).transfer(owner, 100_000e6);

        vm.startPrank(owner);
        IWETHBase(BASE_WETH).deposit{value: 10 ether}();
        IWETHBase(BASE_WETH).approve(address(hook), 10 ether);
        hook.depositOmnibus(BASE_WETH, 10 ether);
        IERC20Base(BASE_USDC).approve(address(hook), 200_000e6);
        hook.depositOmnibus(BASE_USDC, 200_000e6);

        kTaoWeth = PoolKey(BASE_WETH, BASE_TAO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        hook.registerPool(
            kTaoWeth,
            _makeCfg(false, false, false, false, V3_TAO_WETH_30BP, 1800, 600, 1200, 4200, 0.25 ether, 25 ether)
        );
        vm.stopPrank();
    }

    function test_Create2Mask_ZeroProtocolFee_ZeroBeforeSwapDelta_And_QuoterParity() public {
        require((uint160(address(hook)) & ALL_HOOK_MASK) == REQUIRED_MASK, "Hook CREATE2 mask mismatch");
        bytes32 pid = hook.computePoolId(kTaoWeth);

        uint128 svPre = IStateViewBase(SV).getLiquidity(pid);
        require(svPre > 1e18, "StateView.getLiquidity(pid) MUST be > 1e18 BEFORE swap");

        (,, uint24 protocolFee,) = IStateViewBase(SV).getSlot0(pid);
        require(protocolFee == 0, "MIZAN protocolFee MUST be 0%");

        // Direct beforeSwap check via unlocked PM: BeforeSwapDelta MUST == 0
        uint256 snapDirect = vm.snapshotState();
        (bytes4 sel, int256 bsDelta, uint24 feeFlag) = swapper.probeBeforeSwap(
            address(hook),
            kTaoWeth,
            SwapParams(false, -int256(10 ether), 1461446703485210103287273052203988822378723970341)
        );
        require(sel == hook.beforeSwap.selector, "Invalid beforeSwap selector");
        require(bsDelta == 0, "BeforeSwapDelta MUST be 0");
        require((feeFlag & hook.OVERRIDE_FEE_FLAG()) != 0, "OVERRIDE_FEE_FLAG missing");
        vm.revertToState(snapDirect);

        // 0 gwei == 50 gwei == live execution V4Quoter parity
        address taker = address(0xABCD);
        vm.prank(V3_TAO_WETH_30BP);
        IERC20Base(BASE_TAO).transfer(taker, 15 ether);

        vm.txGasPrice(0);
        uint256 s0 = vm.snapshotState();
        (uint256 out0,) = IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, 15 ether, ""));
        vm.revertToState(s0);

        vm.txGasPrice(50 gwei);
        uint256 s50 = vm.snapshotState();
        (uint256 out50,) = IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, 15 ether, ""));
        vm.revertToState(s50);
        require(out0 > 0 && out0 == out50, "0 gwei == 50 gwei V4Quoter parity failed");

        vm.startPrank(taker);
        IERC20Base(BASE_TAO).transfer(address(swapper), 15 ether);
        uint256 realOut = swapper.swapExactIn(kTaoWeth, false, 15 ether);
        vm.stopPrank();
        require(realOut == out0, "0-wei quoter vs live swap parity failed");

        uint128 svPost = IStateViewBase(SV).getLiquidity(pid);
        require(svPost > 1e18, "StateView.getLiquidity(pid) MUST remain > 1e18 AFTER swap");

        uint256 freeTao = hook.vaultBalance(owner, BASE_TAO);
        require(freeTao == hook.omnibusBalance(BASE_TAO), "Tenant vs omnibus TAO balance mismatch");
        require(freeTao >= (15 ether * 995) / 1000, ">= 99.5% acquired TAO must remain free in ERC-6909");
    }

    function test_SpokeIsCurrency0_EurcUsdc_ExactSeamLiquidity() public {
        // Fund owner with 10,000 EURC on hook (bal0 > 0) and register EURC/USDC (spokeIsCurrency0 = true)
        vm.startPrank(owner);
        IERC20Base(BASE_EURC).approve(address(hook), 10_000e6);
        hook.depositOmnibus(BASE_EURC, 10_000e6);

        PoolKey memory kEurcUsdc = PoolKey(BASE_EURC, BASE_USDC, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        hook.registerPool(
            kEurcUsdc,
            _makeCfg(false, true, false, false, V3_EURC_USDC_5BP, 400, 300, 200, 2000, 50e6, 50_000e6)
        );
        vm.stopPrank();

        bytes32 pid = hook.computePoolId(kEurcUsdc);
        uint128 svPre = IStateViewBase(SV).getLiquidity(pid);
        require(svPre > 1e9, "EURC/USDC spokeIsCurrency0=true resting liquidity MUST be active on StateView");

        uint256 balEurcPre = hook.vaultBalance(owner, BASE_EURC);
        require(balEurcPre >= (10_000e6 * 995) / 1000, "EURC resting anchor locked > 0.5% spoke");

        // Swap 10,000 USDC -> EURC (zeroForOne = false) and verify StateView liquidity remains active & >=99.5% USDC free
        address taker = address(0xE111);
        vm.prank(V3_WETH_USDC_5BP);
        IERC20Base(BASE_USDC).transfer(taker, 10_000e6);
        uint256 usdcHookPre = hook.vaultBalance(owner, BASE_USDC);

        vm.startPrank(taker);
        IERC20Base(BASE_USDC).transfer(address(swapper), 10_000e6);
        uint256 eurcOut = swapper.swapExactIn(kEurcUsdc, false, 10_000e6);
        vm.stopPrank();
        require(eurcOut > 7_500e6, "EURC output too low");

        uint128 svPost = IStateViewBase(SV).getLiquidity(pid);
        require(svPost > 1e9, "EURC/USDC post-swap StateView liquidity MUST remain active");
        require(
            hook.vaultBalance(owner, BASE_USDC) >= usdcHookPre + (10_000e6 * 990) / 1000,
            ">=99.0% acquired USDC must stay free in ERC-6909"
        );
    }

    function test_BaseMeadows_AeroCL_Uni_Aero_NoiceCapped() public {
        vm.startPrank(owner);
        PoolKey memory kTaoUsdc = PoolKey(BASE_USDC, BASE_TAO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        PoolKey memory kAeroWeth = PoolKey(BASE_WETH, BASE_AERO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        PoolKey memory kUniWeth = PoolKey(BASE_WETH, BASE_UNI, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        PoolKey memory kNoiceWeth = PoolKey(BASE_WETH, BASE_NOICE, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));

        // TAO/USDC 80bp AeroCL (6-word slot0)
        hook.registerPool(
            kTaoUsdc,
            _makeCfg(false, false, false, false, AERO_TAO_USDC_80BP, 2500, 1000, 1000, 6000, 1_000e6, 25 ether)
        );
        // AERO/WETH 30bp
        hook.registerPool(
            kAeroWeth,
            _makeCfg(false, false, false, false, V3_AERO_WETH_30BP, 1800, 700, 1200, 4200, 0.25 ether, 1_000 ether)
        );
        // UNI/WETH 30bp
        hook.registerPool(
            kUniWeth,
            _makeCfg(false, false, false, false, V3_UNI_WETH_30BP, 1800, 700, 1200, 4200, 0.25 ether, 100 ether)
        );
        // noice/WETH 100bp ($150-capped -> ~0.05 ETH resting seed)
        hook.registerPool(
            kNoiceWeth,
            _makeCfg(false, false, false, false, V3_NOICE_WETH_100BP, 4500, 1500, 2000, 12_000, 0.05 ether, 50_000 ether)
        );
        vm.stopPrank();

        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kTaoUsdc)) > 1e14, "TAO/USDC AeroCL L pre low");
        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kAeroWeth)) > 1e18, "AERO/WETH L pre <= 1e18");
        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kUniWeth)) > 1e18, "UNI/WETH L pre <= 1e18");
        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kNoiceWeth)) > 1e18, "noice/WETH L pre <= 1e18");

        // Swap on AeroCL TAO/USDC + AERO/WETH + UNI/WETH + noice/WETH
        address taker = address(0x5555);
        vm.prank(AERO_TAO_USDC_80BP);
        IERC20Base(BASE_TAO).transfer(taker, 1 ether);
        vm.prank(V3_AERO_WETH_30BP);
        IERC20Base(BASE_AERO).transfer(taker, 100 ether);
        vm.prank(V3_UNI_WETH_30BP);
        IERC20Base(BASE_UNI).transfer(taker, 10 ether);
        vm.prank(V3_NOICE_WETH_100BP);
        IERC20Base(BASE_NOICE).transfer(taker, 1_000 ether);

        vm.startPrank(taker);
        IERC20Base(BASE_TAO).transfer(address(swapper), 1 ether);
        require(swapper.swapExactIn(kTaoUsdc, false, 1 ether) > 0, "AeroCL TAO/USDC swap failed");

        IERC20Base(BASE_AERO).transfer(address(swapper), 100 ether);
        require(swapper.swapExactIn(kAeroWeth, false, 100 ether) > 0, "AERO/WETH swap failed");

        IERC20Base(BASE_UNI).transfer(address(swapper), 10 ether);
        require(swapper.swapExactIn(kUniWeth, false, 10 ether) > 0, "UNI/WETH swap failed");

        IERC20Base(BASE_NOICE).transfer(address(swapper), 1_000 ether);
        require(swapper.swapExactIn(kNoiceWeth, false, 1_000 ether) > 0, "noice/WETH swap failed");
        vm.stopPrank();

        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kAeroWeth)) > 1e18, "AERO/WETH L post <= 1e18");
        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kUniWeth)) > 1e18, "UNI/WETH L post <= 1e18");
        require(IStateViewBase(SV).getLiquidity(hook.computePoolId(kNoiceWeth)) > 1e18, "noice/WETH L post <= 1e18");
    }

    function test_SelfTeleport_And_SelfHealFromZeroRestingLiq() public {
        bytes32 pid = hook.computePoolId(kTaoWeth);
        (uint160 initSp,) = hook.readPoolSlot0(pid);

        // 1. Corrupt slot0 by +120bp (0.6% sqrtP) and verify beforeSwap self-teleports back
        bytes32 stateSlot = keccak256(abi.encodePacked(pid, bytes32(uint256(6))));
        bytes32 raw = vm.load(PM, stateSlot);
        uint160 staleSp = uint160((uint256(initSp) * 1006) / 1000);
        vm.store(PM, stateSlot, bytes32((uint256(raw) & ~uint256(type(uint160).max)) | uint256(staleSp)));

        address taker = address(0xCCCC);
        vm.prank(V3_TAO_WETH_30BP);
        IERC20Base(BASE_TAO).transfer(taker, 5 ether);
        vm.startPrank(taker);
        IERC20Base(BASE_TAO).transfer(address(swapper), 5 ether);
        uint256 outWeth = swapper.swapExactIn(kTaoWeth, false, 5 ether);
        vm.stopPrank();

        (uint160 postSp,) = hook.readPoolSlot0(pid);
        uint256 postDiffBps = postSp > initSp
            ? (uint256(postSp - initSp) * 20_000) / uint256(initSp)
            : (uint256(initSp - postSp) * 20_000) / uint256(initSp);
        require(outWeth > 0 && postDiffBps < 30, "Self-teleport failed");
        require(IStateViewBase(SV).getLiquidity(pid) > 1e18, "Resting anchor missing post-teleport");

        // 2. Self-heal from restingLiq == 0 on a dedicated vault pool (burn restingLiq via withdrawOmnibus)
        address vault = address(0x7777);
        vm.prank(owner);
        hook.authorizeVault(vault, true);

        PoolKey memory kVaultPool = PoolKey(BASE_WETH, BASE_AERO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        vm.prank(owner);
        bytes32 vPid = hook.registerPoolForVault(
            kVaultPool,
            _makeCfg(false, false, false, false, V3_AERO_WETH_30BP, 1800, 700, 1200, 4200, 0.25 ether, 1_000 ether),
            vault
        );
        (,,,,,,,,,,,,,,,,, uint128 rBefore,,,,) = hook.poolConfigs(vPid);
        require(rBefore == 0, "Lazy vault pool must start with restingLiq == 0");

        vm.deal(vault, 5 ether);
        vm.startPrank(vault);
        IWETHBase(BASE_WETH).deposit{value: 3 ether}();
        IWETHBase(BASE_WETH).approve(address(hook), 3 ether);
        hook.depositOmnibus(BASE_WETH, 3 ether);
        vm.stopPrank();

        (,,,,,,,,,,,,,,,,, uint128 rSeeded,,,,) = hook.poolConfigs(vPid);
        require(rSeeded > 0, "Lazy depositOmnibus failed to plant restingLiq");

        // 2a. Verify proportional burn when withdrawing slightly more than free balance
        uint256 freeWeth = hook.vaultBalance(vault, BASE_WETH);
        vm.prank(vault);
        hook.withdrawOmnibus(BASE_WETH, freeWeth + 0.01 ether, payable(vault));
        (,,,,,,,,,,,,,,,,, uint128 rPartial,,,,) = hook.poolConfigs(vPid);
        require(rPartial > 0 && rPartial < rSeeded, "Expected proportional restingLiq burn");

        // 2b. Full exit to restingLiq == 0, deposit spoke-only AERO (keeps restingLiq == 0), then swap WETH -> AERO to self-heal
        vm.prank(vault);
        hook.withdrawAllVaultLiquidity(vPid, payable(vault));
        (,,,,,,,,,,,,,,,,, uint128 rZeroed,,,,) = hook.poolConfigs(vPid);
        require(rZeroed == 0 && hook.vaultBalance(vault, BASE_WETH) == 0, "Expected restingLiq == 0 after full exit");

        vm.prank(V3_AERO_WETH_30BP);
        IERC20Base(BASE_AERO).transfer(vault, 5_000 ether);
        vm.startPrank(vault);
        IERC20Base(BASE_AERO).approve(address(hook), 5_000 ether);
        hook.depositOmnibus(BASE_AERO, 5_000 ether);
        vm.stopPrank();
        (,,,,,,,,,,,,,,,,, uint128 rStillZero,,,,) = hook.poolConfigs(vPid);
        require(rStillZero == 0, "Expected restingLiq == 0 with spoke-only AERO deposit");

        // Execute zeroForOne=true swap (WETH -> AERO) while restingLiq == 0 -> acquires WETH & self-heals restingLiq > 0 in afterSwap!
        vm.deal(taker, 1 ether);
        vm.startPrank(taker);
        IWETHBase(BASE_WETH).deposit{value: 0.5 ether}();
        IWETHBase(BASE_WETH).transfer(address(swapper), 0.5 ether);
        uint256 outAero = swapper.swapExactIn(kVaultPool, true, 0.5 ether);
        vm.stopPrank();
        require(outAero > 0, "Swap from restingLiq == 0 failed");

        (,,,,,,,,,,,,,,,,, uint128 rHealed,,,,) = hook.poolConfigs(vPid);
        require(rHealed > 0 && IStateViewBase(SV).getLiquidity(vPid) > 1e18, "Hook failed to self-heal restingLiq");
    }

    function test_ExactIn_And_ExactOut_SizeConvexAndOvershoot_ZeroBypass() public {
        // Exact-In: 5 TAO (inside 25 TAO cap) vs 50 TAO (2x cap -> sizeConvex + overshoot)
        uint256 s1 = vm.snapshotState();
        (uint256 outSmall,) = IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, 5 ether, ""));
        vm.revertToState(s1);

        uint256 s2 = vm.snapshotState();
        (uint256 outLarge,) = IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, 50 ether, ""));
        vm.revertToState(s2);

        require(outSmall > 0 && outLarge > 0 && outLarge < 10 * outSmall, "Exact-In sizeConvex/overshoot failed");
        uint256 inPenBps = ((10 * outSmall - outLarge) * 10_000) / (10 * outSmall);
        require(inPenBps >= 15, "Exact-In penalty too small");

        // Exact-Out: 0.20 WETH (~2.1 TAO, inside 25 TAO cap) vs 4.00 WETH (~42 TAO, crosses 25 TAO cap)
        uint256 s3 = vm.snapshotState();
        (uint256 inSmall,) =
            IV4QuoterBase(QUOTER).quoteExactOutputSingle(QuoteSingleBase(kTaoWeth, false, 0.20 ether, ""));
        vm.revertToState(s3);

        uint256 s4 = vm.snapshotState();
        (uint256 inLarge,) =
            IV4QuoterBase(QUOTER).quoteExactOutputSingle(QuoteSingleBase(kTaoWeth, false, 4.00 ether, ""));
        vm.revertToState(s4);

        require(inSmall > 0 && inLarge > 20 * inSmall, "Exact-Out bypassed sizeConvex/overshoot");
        uint256 outPenBps = ((inLarge - 20 * inSmall) * 10_000) / (20 * inSmall);
        require(outPenBps >= 15, "Exact-Out penalty too small");
    }

    function testFuzz_SymmetricSizeConvexAndOvershoot(uint96 rawTaoIn, uint96 rawWethOut) public {
        uint128 taoIn = uint128(1 ether + (uint256(rawTaoIn) % 40 ether));
        uint128 taoIn2x = taoIn * 2;

        uint256 s1 = vm.snapshotState();
        (uint256 out1,) = IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, taoIn, ""));
        vm.revertToState(s1);

        uint256 s2 = vm.snapshotState();
        (uint256 out2,) = IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, taoIn2x, ""));
        vm.revertToState(s2);
        require(out1 > 0 && out2 > 0 && out2 <= 2 * out1, "Fuzz exact-in concavity violated");

        uint128 wethOut = uint128(0.05 ether + (uint256(rawWethOut) % 1.0 ether));
        uint128 wethOut2x = wethOut * 2;

        uint256 s3 = vm.snapshotState();
        (uint256 in1,) = IV4QuoterBase(QUOTER).quoteExactOutputSingle(QuoteSingleBase(kTaoWeth, false, wethOut, ""));
        vm.revertToState(s3);

        uint256 s4 = vm.snapshotState();
        (uint256 in2,) = IV4QuoterBase(QUOTER).quoteExactOutputSingle(QuoteSingleBase(kTaoWeth, false, wethOut2x, ""));
        vm.revertToState(s4);
        require(in1 > 0 && in2 >= 2 * in1, "Fuzz exact-out convexity violated");
    }

    function test_SpotVs36sTwap_FlashManipulationAndPostDriftGuards() public {
        // 1. +5% V3 spot flash manipulation -> AnchorDivergenceExceeded
        bytes32 rawSlot0 = vm.load(V3_TAO_WETH_30BP, bytes32(0));
        uint160 oldSp = uint160(uint256(rawSlot0));
        uint160 manipSp = uint160((uint256(oldSp) * 1025) / 1000);
        uint256 snap = vm.snapshotState();
        vm.store(
            V3_TAO_WETH_30BP, bytes32(0), bytes32((uint256(rawSlot0) & ~uint256(type(uint160).max)) | uint256(manipSp))
        );
        vm.expectRevert();
        IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kTaoWeth, false, 10 ether, ""));
        vm.revertToState(snap);

        // 2. Direct PM call verifies exact AnchorDivergenceExceeded selector
        vm.store(
            V3_TAO_WETH_30BP, bytes32(0), bytes32((uint256(rawSlot0) & ~uint256(type(uint160).max)) | uint256(manipSp))
        );
        vm.prank(PM);
        vm.expectPartialRevert(MizanOmnibusV3Hook.AnchorDivergenceExceeded.selector);
        hook.beforeSwap(
            address(swapper),
            kTaoWeth,
            SwapParams(false, -int256(10 ether), 1461446703485210103287273052203988822378723970341),
            ""
        );
        vm.revertToState(snap);

        // 3. Slot0AnchorDriftExceeded when post-swap price drags beyond maxPostDriftBps (tight 5bp pool)
        PoolKey memory kTight = PoolKey(BASE_WETH, BASE_AERO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        MizanOmnibusV3Hook.OmnibusV3Config memory cfgTight =
            _makeCfg(false, false, false, false, V3_AERO_WETH_30BP, 1800, 700, 0, 1800, 0.25 ether, 1_000 ether);
        cfgTight.maxPostDriftBps = 5;
        vm.prank(owner);
        hook.registerPool(kTight, cfgTight);

        address taker = address(0xD222);
        vm.prank(V3_AERO_WETH_30BP);
        IERC20Base(BASE_AERO).transfer(taker, 200_000 ether);
        vm.startPrank(taker);
        IERC20Base(BASE_AERO).transfer(address(swapper), 200_000 ether);
        vm.expectRevert();
        swapper.swapExactIn(kTight, false, 200_000 ether);
        vm.stopPrank();
    }

    function test_DST_Safe_WeekendAirGap_EurcAndPaxg_And_DepegLvrFloor() public {
        vm.prank(PCS_PAXG_USDC_5BP);
        IERC20Base(BASE_PAXG).transfer(owner, 10 ether);

        vm.startPrank(owner);
        IERC20Base(BASE_EURC).approve(address(hook), 100_000e6);
        hook.depositOmnibus(BASE_EURC, 100_000e6);
        IERC20Base(BASE_PAXG).approve(address(hook), 10 ether);
        hook.depositOmnibus(BASE_PAXG, 10 ether);

        PoolKey memory kEurcWknd = PoolKey(BASE_EURC, BASE_USDC, hook.DYNAMIC_FEE_FLAG(), 20, address(hook));
        hook.registerPool(
            kEurcWknd,
            _makeCfg(false, true, true, true, V3_EURC_USDC_5BP, 600, 400, 500, 3000, 5_000e6, 50_000e6)
        );
        bytes32 eurcPid = hook.computePoolId(kEurcWknd);

        PoolKey memory kPaxgWknd = PoolKey(BASE_USDC, BASE_PAXG, hook.DYNAMIC_FEE_FLAG(), 20, address(hook));
        hook.registerPool(
            kPaxgWknd,
            _makeCfg(false, false, true, true, PCS_PAXG_USDC_5BP, 600, 400, 500, 3000, 5_000e6, 50 ether)
        );

        // Configure BlackoutSchedule with aggressive 0.50 bp undercut + -200bp weekend depeg test
        (bool okS, bytes memory rawS) = V3_EURC_USDC_5BP.staticcall(abi.encodeWithSelector(0x3850c7bd));
        require(okS && rawS.length >= 32, "slot0 read failed");
        uint160 eurcSp = abi.decode(rawS, (uint160));
        // friCloseSqrtP = +100bp sqrtP (+200bp price) above spot -> spot is at a -200bp weekend depeg!
        uint160 friCloseSp = uint160((uint256(eurcSp) * 1010) / 1000);
        hook.setBlackoutConfig(
            eurcPid,
            MizanOmnibusV3Hook.BlackoutSchedule({
                enabled: true,
                enableMeanRevSkew: true,
                blackoutUndercutPips: 380,
                makerAccumFeePips: 50,
                makerShieldFeePips: 6_000,
                excursionTriggerBps: 20,
                friCloseSqrtP: friCloseSp
            })
        );
        vm.stopPrank();

        uint256 baseWeek = ((block.timestamp + 259_200) / 604_800) * 604_800 - 259_200;
        uint256 wedNoon     = baseWeek + 2 * 86_400 + 43_200;
        uint256 satNoon     = baseWeek + 5 * 86_400 + 43_200;
        uint256 sun2205_EDT = baseWeek + 6 * 86_400 + 22 * 3600 + 300;
        uint256 sun2300_EST = baseWeek + 6 * 86_400 + 23 * 3600;
        uint256 mon0045_UTC = baseWeek + 7 * 86_400 + 45 * 60;

        uint256[4] memory blockedTimes = [wedNoon, sun2205_EDT, sun2300_EST, mon0045_UTC];
        for (uint256 i = 0; i < blockedTimes.length; i++) {
            vm.warp(blockedTimes[i]);
            vm.expectRevert();
            IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kEurcWknd, false, 1_000e6, ""));
            vm.expectRevert();
            IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kPaxgWknd, false, 1 ether, ""));
        }

        // Saturday clean quote succeeds on EURC/USDC & PAXG/USDC
        vm.warp(satNoon);
        uint256 snapSat = vm.snapshotState();
        (uint256 satEurcOut,) =
            IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kEurcWknd, false, 1_000e6, ""));
        vm.revertToState(snapSat);
        require(satEurcOut > 0, "Saturday EURC/USDC quote failed");

        uint256 snapPaxg = vm.snapshotState();
        (uint256 satPaxgOut,) =
            IV4QuoterBase(QUOTER).quoteExactInputSingle(QuoteSingleBase(kPaxgWknd, true, 5_000e6, ""));
        vm.revertToState(snapPaxg);
        require(satPaxgOut > 0, "Saturday PAXG/USDC quote failed");

        // Unconditional fRep = max(candidateFee, lvrFloorPips) even during -200bp weekend depeg:
        uint256 snapFee = vm.snapshotState();
        (,, uint24 feeAndFlag) = swapper.probeBeforeSwap(
            address(hook),
            kEurcWknd,
            SwapParams(true, -int256(1_000e6), 4295128740)
        );
        uint24 appliedFee = feeAndFlag & 0x3FFFFF;
        require(appliedFee >= 600, "fRep MUST remain >= lvrFloorPips (600 pips) during -200bp weekend depeg");
        vm.revertToState(snapFee);
    }

    function testFuzz_WeekendAirGapAndLvrFloorRegimes(uint32 weekOffsetSec, bool zeroForOne) public {
        vm.startPrank(owner);
        IERC20Base(BASE_EURC).approve(address(hook), 50_000e6);
        hook.depositOmnibus(BASE_EURC, 50_000e6);
        PoolKey memory kWknd = PoolKey(BASE_EURC, BASE_USDC, hook.DYNAMIC_FEE_FLAG(), 40, address(hook));
        MizanOmnibusV3Hook.OmnibusV3Config memory cfgWknd =
            _makeCfg(false, true, true, true, V3_EURC_USDC_5BP, 600, 400, 0, 2000, 5_000e6, 50_000e6);
        cfgWknd.halfWidthTicks = 40;
        hook.registerPool(kWknd, cfgWknd);
        bytes32 pid = hook.computePoolId(kWknd);
        hook.setBlackoutConfig(
            pid,
            MizanOmnibusV3Hook.BlackoutSchedule({
                enabled: true,
                enableMeanRevSkew: true,
                blackoutUndercutPips: 100, // deliberately below lvrFloor
                makerAccumFeePips: 50,
                makerShieldFeePips: 5_000,
                excursionTriggerBps: 10,
                friCloseSqrtP: 82_000_000_000_000_000_000_000_000_000
            })
        );
        vm.stopPrank();

        uint256 baseWeek = ((block.timestamp + 259_200) / 604_800) * 604_800 - 259_200;
        uint256 sowTarget = uint256(weekOffsetSec) % 604_800;
        vm.warp(baseWeek + sowTarget);

        uint256 airgapStart = hook.COMEX_AIRGAP_START_SEC();
        uint256 airgapEnd = hook.COMEX_AIRGAP_END_SEC();
        uint256 wkndOpen = hook.WEEKEND_OPEN_SEC();

        uint160 lim = zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341;
        SwapParams memory sp = SwapParams(zeroForOne, -int256(100e6), lim);

        if (sowTarget >= airgapStart || sowTarget < airgapEnd) {
            vm.prank(PM);
            vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.ComexReopenAirGapActive.selector, sowTarget));
            hook.beforeSwap(address(swapper), kWknd, sp, "");
        } else if (sowTarget < wkndOpen) {
            vm.prank(PM);
            vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.WeekendWindowClosed.selector, sowTarget));
            hook.beforeSwap(address(swapper), kWknd, sp, "");
        } else {
            (,, uint24 feeFlag) = swapper.probeBeforeSwap(address(hook), kWknd, sp);
            uint24 feePips = feeFlag & 0x3FFFFF;
            bool isRecycling = !zeroForOne; // spokeIsCurrency0 = true -> !zeroForOne
            uint24 minFloor = isRecycling ? 400 : 600;
            require(feePips >= minFloor, "Fuzz LVR floor violated");
        }
    }

    function test_HalalWhitelist_And_HardExcludedTokens_Revert() public {
        address[5] memory excluded = [BASE_VVV, BASE_AAVE, BASE_MORPHO, BASE_CBETH, BASE_WSTETH];

        vm.startPrank(owner);
        for (uint256 i = 0; i < excluded.length; i++) {
            address bad = excluded[i];

            vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.NonHalalOrExcludedToken.selector, bad));
            hook.setHalalToken(bad, true);

            PoolKey memory kBad = PoolKey(
                bad < BASE_WETH ? bad : BASE_WETH,
                bad < BASE_WETH ? BASE_WETH : bad,
                hook.DYNAMIC_FEE_FLAG(),
                10,
                address(hook)
            );
            vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.NonHalalOrExcludedToken.selector, bad));
            hook.registerPool(
                kBad,
                _makeCfg(false, false, false, false, V3_TAO_WETH_30BP, 1800, 600, 1000, 4200, 0.1 ether, 10 ether)
            );
        }

        // Arbitrary unwhitelisted token also hard-reverts
        address unknownTok = address(0xdEADbeEF00000000000000000000000000000001);
        PoolKey memory kUnk = PoolKey(
            unknownTok < BASE_USDC ? unknownTok : BASE_USDC,
            unknownTok < BASE_USDC ? BASE_USDC : unknownTok,
            hook.DYNAMIC_FEE_FLAG(),
            10,
            address(hook)
        );
        vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.NonHalalOrExcludedToken.selector, unknownTok));
        hook.registerPool(
            kUnk,
            _makeCfg(false, false, false, false, V3_WETH_USDC_5BP, 500, 500, 500, 2000, 100e6, 10 ether)
        );
        vm.stopPrank();
    }

    function test_CloneFactory_LazyAnchorLaunch_And_PolTaxSplitter10Pct() public {
        address mizanTreasury = address(0x9991);
        address daoTreasury = address(0x9992);
        address lp = address(0x4444);

        // Deploy implementation (asset_ == address(0)) and factory
        MizanAlphaVaultV2 impl = new MizanAlphaVaultV2(
            address(0), address(0), address(0), bytes32(0), address(0), false, address(0), 0, 0, "", ""
        );
        MizanCloneFactory factory = new MizanCloneFactory(PM, hook, address(impl), mizanTreasury, 1000);
        vm.prank(owner);
        hook.setCloneFactory(address(factory));

        PoolKey memory kClone = PoolKey(BASE_WETH, BASE_USDC, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        MizanOmnibusV3Hook.OmnibusV3Config memory cfg =
            _makeCfg(false, true, false, false, V3_WETH_USDC_5BP, 500, 400, 500, 2000, 1_000e6, 20_000e6);

        (address vaultAddr, address splitterAddr, bytes32 pid) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Mizan Base WETH/USDC Alpha",
                vaultSymbol: "mzWETH-USDC",
                asset: BASE_USDC,
                baseToken: BASE_WETH,
                daoTreasury: daoTreasury,
                feeRecipient: address(0),
                perfFeeBps: 2000,
                ujrahShareBps: 1000,
                initPx1e8: 250_000_000_000,
                poolKey: kClone,
                poolCfg: cfg
            })
        );

        require(hook.authorizedVaults(vaultAddr), "Vault clone not authorized");
        require(hook.vaultPoolId(vaultAddr) == pid, "Vault poolId mismatch");
        (,,,,,,,,,,,,,,,,, uint128 rZero,,,,) = hook.poolConfigs(pid);
        require(rZero == 0, "Zero-balance lazy anchor MUST start with restingLiq == 0");

        // LP deposits $5,850 USDC + vault pushes idle into Omnibus -> resting anchor auto-plants!
        MizanAlphaVaultV2 vault = MizanAlphaVaultV2(payable(vaultAddr));
        vm.prank(V3_WETH_USDC_5BP);
        IERC20Base(BASE_USDC).transfer(lp, 5_850e6);

        vm.startPrank(lp);
        IERC20Base(BASE_USDC).approve(vaultAddr, 5_850e6);
        uint256 shares = vault.deposit(5_850e6, lp);
        vm.stopPrank();
        require(shares > 0, "Deposit shares == 0");

        (uint256 pushedAsset,) = vault.deployIdleToOmnibus();
        require(pushedAsset == 5_850e6, "deployIdleToOmnibus asset mismatch");

        (,,,,,,,,,,,,,,,,, uint128 rPlanted,,,,) = hook.poolConfigs(pid);
        require(rPlanted > 0, "Lazy anchor failed to plant on deposit");

        // Verify MizanPOLTaxDiversionSplitter 10% Ujrah split via distribute()
        vm.prank(lp);
        vault.transfer(splitterAddr, 1_000_000_000);
        (uint256 mizanAmt, uint256 daoAmt) = MizanPOLTaxDiversionSplitter(splitterAddr).distribute(vaultAddr);
        require(mizanAmt == 100_000_000 && daoAmt == 900_000_000, "10% Ujrah splitter math mismatch");
        require(vault.balanceOf(mizanTreasury) == 100_000_000, "Mizan treasury did not receive 10%");
        require(vault.balanceOf(daoTreasury) == 900_000_000, "DAO treasury did not receive 90%");
    }
}
