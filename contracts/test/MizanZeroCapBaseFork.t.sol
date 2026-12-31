// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    MizanZeroCapUnlockExecutor,
    PoolKey,
    IERC20,
    IWETH9,
    IUniV3Pool,
    IV3OpenFeeAdapter,
    IV4FeeAdapter,
    IFirepit
} from "../MizanZeroCapUnlockExecutor.sol";

interface VmZeroCap {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function deal(address who, uint256 newBalance) external;
    function prank(address msgSender) external;
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
    function expectRevert() external;
    function expectRevert(bytes4 selector) external;
    function expectRevert(bytes calldata revertData) external;
    function expectPartialRevert(bytes4 selector) external;
}

interface IUniV3FactoryZC {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

/// @title MizanZeroCapBaseForkTest
/// @notice Base Mainnet (chainId = 8453) fork verification suite for MizanZeroCapUnlockExecutor v2.
contract MizanZeroCapBaseForkTest {
    VmZeroCap internal constant vm = VmZeroCap(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant BASE_V4_PM      = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant BASE_V3_FACTORY = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;
    address internal constant BASE_WETH       = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC       = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_UNI        = 0xc3De830EA07524a0761646a6a4e4be0e114a3C83;
    address internal constant BASE_CBBTC      = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address internal constant BASE_EURC       = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;

    address internal constant BASE_AAVE       = 0x63706e401c06ac8513145b7687A14804d17f814b;
    address internal constant BASE_MORPHO     = 0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842;
    address internal constant BASE_CBETH      = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant BASE_WSTETH     = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;

    address internal constant BASE_TOKEN_JAR  = 0x9bD25e67bF390437C8fAF480AC735a27BcF6168c;
    address internal constant BASE_FIREPIT    = 0xFf77c0ED0B6b13A20446969107E5867abc46f53a;
    address internal constant BASE_V3_ADAPTER = 0xaBEA76658b205696d49B5F91b2a03536cB8A3bE1;
    address internal constant BASE_V4_ADAPTER = 0xc53DD825dedBE7814562528A1A30e8e5BCbB4b55;

    uint160 internal constant MIN_SQRT_PRICE_PLUS_1 = 4295128740;

    address internal v3WethUsdc5bp;
    address internal v3WethUsdc1bp;
    address internal v3WethUsdc30bp;
    address internal v3UniWeth30bp;
    address internal v3UniWeth100bp;
    address internal v3UniUsdc30bp;
    address internal v3AaveWeth30bp;

    MizanZeroCapUnlockExecutor internal exec;

    function setUp() public {
        if (block.chainid != 8453) {
            vm.createSelectFork("https://base-rpc.publicnode.com");
        }
        require(block.chainid == 8453, "Must execute on Base Mainnet fork (chainId=8453)");

        address[] memory halal = new address[](3);
        halal[0] = BASE_USDC;
        halal[1] = BASE_CBBTC;
        halal[2] = BASE_EURC;

        exec = new MizanZeroCapUnlockExecutor(
            BASE_V4_PM, BASE_WETH, BASE_UNI, BASE_V3_ADAPTER, BASE_V4_ADAPTER, BASE_FIREPIT, halal
        );

        IUniV3FactoryZC fac = IUniV3FactoryZC(BASE_V3_FACTORY);
        v3WethUsdc5bp  = fac.getPool(BASE_WETH, BASE_USDC, 500);
        v3WethUsdc1bp  = fac.getPool(BASE_WETH, BASE_USDC, 100);
        v3WethUsdc30bp = fac.getPool(BASE_WETH, BASE_USDC, 3000);
        v3UniWeth30bp  = fac.getPool(BASE_WETH, BASE_UNI, 3000);
        v3UniWeth100bp = fac.getPool(BASE_WETH, BASE_UNI, 10000);
        v3UniUsdc30bp  = fac.getPool(BASE_USDC, BASE_UNI, 3000);
        v3AaveWeth30bp = fac.getPool(BASE_WETH, BASE_AAVE, 3000);
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata) external {
        if (a0 > 0) {
            (bool ok,) = IUniV3Pool(msg.sender).token0().call(abi.encodeWithSelector(0xa9059cbb, msg.sender, uint256(a0)));
            require(ok);
        }
        if (a1 > 0) {
            (bool ok,) = IUniV3Pool(msg.sender).token1().call(abi.encodeWithSelector(0xa9059cbb, msg.sender, uint256(a1)));
            require(ok);
        }
    }

    function test_1_LiveBase_FirepitConstantsAndPermissionlessCollect() public {
        require(IFirepit(BASE_FIREPIT).threshold() == 2000 ether, "threshold != 2000 UNI");
        require(IFirepit(BASE_FIREPIT).MAX_RELEASE_LENGTH() == 20, "MAX_RELEASE_LENGTH != 20");
        require(IFirepit(BASE_FIREPIT).TOKEN_JAR() == BASE_TOKEN_JAR, "TOKEN_JAR mismatch");

        IV3OpenFeeAdapter.CollectParams[] memory v3p = new IV3OpenFeeAdapter.CollectParams[](2);
        v3p[0] = IV3OpenFeeAdapter.CollectParams({
            pool: v3WethUsdc5bp, amount0Requested: type(uint128).max, amount1Requested: type(uint128).max
        });
        v3p[1] = IV3OpenFeeAdapter.CollectParams({
            pool: v3UniWeth30bp, amount0Requested: type(uint128).max, amount1Requested: type(uint128).max
        });
        IV3OpenFeeAdapter(BASE_V3_ADAPTER).collect(v3p);

        IV4FeeAdapter.CollectParams[] memory v4p = new IV4FeeAdapter.CollectParams[](2);
        v4p[0] = IV4FeeAdapter.CollectParams({currency: address(0), amount: 0});
        v4p[1] = IV4FeeAdapter.CollectParams({currency: BASE_USDC, amount: 0});
        IV4FeeAdapter(BASE_V4_ADAPTER).collect(v4p);

        require(
            IERC20(BASE_WETH).balanceOf(BASE_TOKEN_JAR) + IERC20(BASE_USDC).balanceOf(BASE_TOKEN_JAR)
                + BASE_TOKEN_JAR.balance > 0,
            "Expected live TokenJar non-zero balance after collect"
        );
    }

    function test_2_LiveBase_MultiVenue_2000UniSplit_SlippageCrush() public {
        vm.deal(address(this), 40 ether);
        IWETH9(BASE_WETH).deposit{value: 30 ether}();
        (bool ok,) = BASE_WETH.call(abi.encodeWithSelector(0xa9059cbb, address(exec), 30 ether));
        require(ok);

        // Baseline 1: 2,000 UNI strictly on 30bp (may revert if pool depth < 2,000 UNI, or pay steep slippage)
        uint256 snap30 = vm.snapshotState();
        MizanZeroCapUnlockExecutor.UniSourceLeg[] memory single30 = new MizanZeroCapUnlockExecutor.UniSourceLeg[](1);
        single30[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth30bp, zeroForOne: true, exactUniOut: 2000 ether, payToken: BASE_WETH
        });
        uint256 w0 = IERC20(BASE_WETH).balanceOf(address(exec));
        uint256 wSpent30 = type(uint256).max;
        try exec.executeMultiVenueUniSplit(single30) {
            wSpent30 = w0 - IERC20(BASE_WETH).balanceOf(address(exec));
        } catch {}
        vm.revertToState(snap30);

        // Baseline 2: 2,000 UNI strictly on 100bp
        uint256 snap100 = vm.snapshotState();
        MizanZeroCapUnlockExecutor.UniSourceLeg[] memory single100 = new MizanZeroCapUnlockExecutor.UniSourceLeg[](1);
        single100[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth100bp, zeroForOne: true, exactUniOut: 2000 ether, payToken: BASE_WETH
        });
        exec.executeMultiVenueUniSplit(single100);
        uint256 wSpent100 = w0 - IERC20(BASE_WETH).balanceOf(address(exec));
        vm.revertToState(snap100);

        // Multi-venue split: 200 UNI (30bp) + 1800 UNI (100bp) beats 100bp single-pool and any thin-30bp route
        MizanZeroCapUnlockExecutor.UniSourceLeg[] memory splitLegs = new MizanZeroCapUnlockExecutor.UniSourceLeg[](2);
        splitLegs[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth30bp, zeroForOne: true, exactUniOut: 200 ether, payToken: BASE_WETH
        });
        splitLegs[1] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth100bp, zeroForOne: true, exactUniOut: 1800 ether, payToken: BASE_WETH
        });

        uint256 uniOut = exec.executeMultiVenueUniSplit(splitLegs);
        uint256 wSpentSplit = w0 - IERC20(BASE_WETH).balanceOf(address(exec));

        require(uniOut == 2000 ether, "Exact 2000 UNI out failed");
        require(wSpentSplit < wSpent100, "2-venue split failed to beat 100bp single-pool cost");
        if (wSpent30 != type(uint256).max) {
            require(wSpentSplit < wSpent30, "2-venue split failed to beat 30bp single-pool cost");
        }
    }

    function test_3_LiveBase_ZeroCapital_V4Unlock_RevertAndZeroAmtGuards() public {
        require(address(exec).balance == 0 && IERC20(BASE_WETH).balanceOf(address(exec)) == 0, "Not zero cap");

        PoolKey memory v4EthUsdc = PoolKey({
            currency0: address(0), currency1: BASE_USDC, fee: 500, tickSpacing: 10, hooks: address(0)
        });
        MizanZeroCapUnlockExecutor.V3SwapStep[] memory v3s = new MizanZeroCapUnlockExecutor.V3SwapStep[](1);
        v3s[0] = MizanZeroCapUnlockExecutor.V3SwapStep({pool: v3WethUsdc1bp, zeroForOne: false, amountIn: 0});

        // 1. v4AmountSpecified == 0 MUST revert InvalidAmountSpecified
        MizanZeroCapUnlockExecutor.V4UnlockCycleParams memory cpZero = MizanZeroCapUnlockExecutor.V4UnlockCycleParams({
            v4Key: v4EthUsdc, v4ZeroForOne: true, v4AmountSpecified: 0,
            v3Steps: v3s, profitToken: BASE_WETH, minProfit: 1
        });
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidAmountSpecified.selector);
        exec.executeV4UnlockAtomicCycle(cpZero);

        // 2. Unprofitable route MUST revert (ZeroCapitalProfitInsufficient / settlement failure)
        MizanZeroCapUnlockExecutor.V4UnlockCycleParams memory cpLoss = MizanZeroCapUnlockExecutor.V4UnlockCycleParams({
            v4Key: v4EthUsdc, v4ZeroForOne: true, v4AmountSpecified: -int256(0.1 ether),
            v3Steps: v3s, profitToken: BASE_WETH, minProfit: 1
        });
        vm.expectRevert();
        exec.executeV4UnlockAtomicCycle(cpLoss);
    }

    function test_4_LiveBase_ZeroCapital_V4Unlock_ProfitableArb() public {
        require(address(exec).balance == 0 && IERC20(BASE_WETH).balanceOf(address(exec)) == 0, "Not zero cap");
        vm.deal(address(this), 2501 ether);
        IWETH9(BASE_WETH).deposit{value: 2500 ether}();
        IUniV3Pool(v3WethUsdc30bp).swap(address(this), true, int256(2500 ether), MIN_SQRT_PRICE_PLUS_1, "");

        PoolKey memory v4EthUsdc = PoolKey({
            currency0: address(0), currency1: BASE_USDC, fee: 500, tickSpacing: 10, hooks: address(0)
        });
        MizanZeroCapUnlockExecutor.V3SwapStep[] memory v3s = new MizanZeroCapUnlockExecutor.V3SwapStep[](1);
        v3s[0] = MizanZeroCapUnlockExecutor.V3SwapStep({pool: v3WethUsdc30bp, zeroForOne: false, amountIn: 0});

        uint256 profitWeth = exec.executeV4UnlockAtomicCycle(
            MizanZeroCapUnlockExecutor.V4UnlockCycleParams({
                v4Key: v4EthUsdc, v4ZeroForOne: true, v4AmountSpecified: -int256(1 ether),
                v3Steps: v3s, profitToken: BASE_WETH, minProfit: 0.001 ether
            })
        );
        require(profitWeth >= 0.001 ether, "Expected >= 0.001 WETH pure $0-cap profit");
    }

    function test_5_LiveBase_ZeroCapital_EndToEnd_FirepitRelease() public {
        require(address(exec).balance == 0 && IERC20(BASE_WETH).balanceOf(address(exec)) == 0, "Exec must start at 0");
        require(IERC20(BASE_UNI).balanceOf(address(exec)) == 0, "Exec must start at 0 UNI");

        // Measure current 2-venue WETH cost of 2,000 UNI cleanly in a snapshot, then fund TokenJar slightly above cost
        uint256 snap = vm.snapshotState();
        vm.deal(address(this), 20 ether);
        IWETH9(BASE_WETH).deposit{value: 15 ether}();
        (bool ok0,) = BASE_WETH.call(abi.encodeWithSelector(0xa9059cbb, address(exec), 15 ether));
        require(ok0);
        MizanZeroCapUnlockExecutor.UniSourceLeg[] memory legs = new MizanZeroCapUnlockExecutor.UniSourceLeg[](2);
        legs[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth30bp, zeroForOne: true, exactUniOut: 800 ether, payToken: BASE_WETH
        });
        legs[1] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth100bp, zeroForOne: true, exactUniOut: 1200 ether, payToken: BASE_WETH
        });
        exec.executeMultiVenueUniSplit(legs);
        uint256 uniCostWeth = 15 ether - IERC20(BASE_WETH).balanceOf(address(exec));
        vm.revertToState(snap);

        uint256 jarSeed = uniCostWeth + 0.30 ether;
        vm.deal(address(this), jarSeed + 1 ether);
        IWETH9(BASE_WETH).deposit{value: jarSeed}();
        (bool ok,) = BASE_WETH.call(abi.encodeWithSelector(0xa9059cbb, BASE_TOKEN_JAR, jarSeed));
        require(ok);

        IV3OpenFeeAdapter.CollectParams[] memory v3c = new IV3OpenFeeAdapter.CollectParams[](1);
        v3c[0] = IV3OpenFeeAdapter.CollectParams({
            pool: v3WethUsdc5bp, amount0Requested: type(uint128).max, amount1Requested: type(uint128).max
        });
        IV4FeeAdapter.CollectParams[] memory v4c = new IV4FeeAdapter.CollectParams[](1);
        v4c[0] = IV4FeeAdapter.CollectParams({currency: address(0), amount: 0});

        address[] memory assets = new address[](3);
        assets[0] = address(0);
        assets[1] = BASE_WETH;
        assets[2] = BASE_USDC;

        MizanZeroCapUnlockExecutor.V3SwapStep[] memory liqs = new MizanZeroCapUnlockExecutor.V3SwapStep[](1);
        liqs[0] = MizanZeroCapUnlockExecutor.V3SwapStep({pool: v3WethUsdc1bp, zeroForOne: false, amountIn: 0});

        uint256 nonceBefore = IFirepit(BASE_FIREPIT).nonce();
        uint256 netWeth = exec.executeBaseFirepitKnapsackSweep(
            MizanZeroCapUnlockExecutor.FirepitKnapsackParams({
                v3Collects: v3c, v4Collects: v4c, uniLegs: legs,
                releaseAssets: assets, liquidations: liqs,
                maxUniSpent: 0,
                expectedUniCostWeth: 0,
                minProfitWeth: 0.05 ether
            })
        );

        require(IFirepit(BASE_FIREPIT).nonce() == nonceBefore + 1, "Firepit nonce did not increment");
        require(netWeth >= 0.05 ether, "Expected >= 0.05 WETH pure-spot net profit");
        require(IERC20(BASE_UNI).balanceOf(address(exec)) == 0, "Zero UNI residue invariant");
    }

    function test_6_SecurityCallbackAuth_OnlyOwner_And_MaxReleaseGuard() public {
        address[] memory emptyAssets = new address[](0);
        MizanZeroCapUnlockExecutor.FirepitKnapsackParams memory pEmpty;
        pEmpty.releaseAssets = emptyAssets;
        vm.expectRevert(MizanZeroCapUnlockExecutor.MaxReleaseLengthExceeded.selector);
        exec.executeBaseFirepitKnapsackSweep(pEmpty);

        address[] memory tooMany = new address[](21);
        MizanZeroCapUnlockExecutor.FirepitKnapsackParams memory p;
        p.releaseAssets = tooMany;
        vm.expectRevert(MizanZeroCapUnlockExecutor.MaxReleaseLengthExceeded.selector);
        exec.executeBaseFirepitKnapsackSweep(p);

        vm.prank(address(0xBEEF));
        vm.expectRevert(MizanZeroCapUnlockExecutor.Unauthorized.selector);
        exec.executeBaseFirepitKnapsackSweep(p);

        vm.prank(address(0xBEEF));
        vm.expectRevert(MizanZeroCapUnlockExecutor.Unauthorized.selector);
        exec.setHalalToken(BASE_USDC, false);

        vm.prank(address(0xBEEF));
        vm.expectRevert(MizanZeroCapUnlockExecutor.Unauthorized.selector);
        exec.withdrawToken(BASE_WETH, address(0xBEEF), 1);

        vm.prank(address(0xBEEF));
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.uniswapV3SwapCallback(100, 0, abi.encode(uint8(3), BASE_WETH));

        vm.prank(address(0xBEEF));
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.pancakeV3SwapCallback(100, 0, abi.encode(uint8(3), BASE_WETH));

        vm.prank(address(0xBEEF));
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.unlockCallback("");
    }

    function test_7_NonHalalTokenForbidden_AllRibaAndLstPaths() public {
        address[4] memory forbidden = [BASE_AAVE, BASE_MORPHO, BASE_CBETH, BASE_WSTETH];

        for (uint256 i = 0; i < forbidden.length; i++) {
            address bad = forbidden[i];

            // 1. Constructor rejects forbidden token
            address[] memory initBad = new address[](1);
            initBad[0] = bad;
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, bad));
            new MizanZeroCapUnlockExecutor(
                BASE_V4_PM, BASE_WETH, BASE_UNI, BASE_V3_ADAPTER, BASE_V4_ADAPTER, BASE_FIREPIT, initBad
            );

            // 2. setHalalToken(..., true) rejects forbidden token
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, bad));
            exec.setHalalToken(bad, true);

            // 3. executeBaseFirepitKnapsackSweep releaseAssets[] rejects forbidden token
            address[] memory badAssets = new address[](2);
            badAssets[0] = BASE_WETH;
            badAssets[1] = bad;
            MizanZeroCapUnlockExecutor.FirepitKnapsackParams memory pBad;
            pBad.releaseAssets = badAssets;
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, bad));
            exec.executeBaseFirepitKnapsackSweep(pBad);

            // 4. executeBaseFirepitKnapsackSweep uniLegs.payToken rejects forbidden token
            MizanZeroCapUnlockExecutor.FirepitKnapsackParams memory pBadLeg;
            pBadLeg.releaseAssets = new address[](1);
            pBadLeg.releaseAssets[0] = BASE_WETH;
            pBadLeg.uniLegs = new MizanZeroCapUnlockExecutor.UniSourceLeg[](1);
            pBadLeg.uniLegs[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
                v3Pool: v3UniWeth30bp, zeroForOne: true, exactUniOut: 100 ether, payToken: bad
            });
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, bad));
            exec.executeBaseFirepitKnapsackSweep(pBadLeg);

            // 5. executeV4UnlockAtomicCycle currency0/1 & profitToken reject forbidden token
            PoolKey memory kBad0 = PoolKey({
                currency0: bad < BASE_WETH ? bad : BASE_WETH,
                currency1: bad < BASE_WETH ? BASE_WETH : bad,
                fee: 500,
                tickSpacing: 10,
                hooks: address(0)
            });
            MizanZeroCapUnlockExecutor.V4UnlockCycleParams memory cpBadKey;
            cpBadKey.v4Key = kBad0;
            cpBadKey.v4ZeroForOne = true;
            cpBadKey.v4AmountSpecified = -1e15;
            cpBadKey.profitToken = BASE_WETH;
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, bad));
            exec.executeV4UnlockAtomicCycle(cpBadKey);

            MizanZeroCapUnlockExecutor.V4UnlockCycleParams memory cpBadProfit;
            cpBadProfit.v4Key = PoolKey({
                currency0: address(0), currency1: BASE_USDC, fee: 500, tickSpacing: 10, hooks: address(0)
            });
            cpBadProfit.v4ZeroForOne = true;
            cpBadProfit.v4AmountSpecified = -1e15;
            cpBadProfit.profitToken = bad;
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, bad));
            exec.executeV4UnlockAtomicCycle(cpBadProfit);
        }

        // 6. v3Steps[] inside executeV4UnlockAtomicCycle rejects forbidden pool token (AAVE/WETH 30bp)
        if (v3AaveWeth30bp != address(0)) {
            MizanZeroCapUnlockExecutor.V3SwapStep[] memory badV3 = new MizanZeroCapUnlockExecutor.V3SwapStep[](1);
            badV3[0] = MizanZeroCapUnlockExecutor.V3SwapStep({pool: v3AaveWeth30bp, zeroForOne: true, amountIn: 0});
            MizanZeroCapUnlockExecutor.V4UnlockCycleParams memory cpBadV3;
            cpBadV3.v4Key = PoolKey({
                currency0: address(0), currency1: BASE_USDC, fee: 500, tickSpacing: 10, hooks: address(0)
            });
            cpBadV3.v4ZeroForOne = true;
            cpBadV3.v4AmountSpecified = -1e15;
            cpBadV3.v3Steps = badV3;
            cpBadV3.profitToken = BASE_WETH;
            vm.expectRevert(
                abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, BASE_AAVE)
            );
            exec.executeV4UnlockAtomicCycle(cpBadV3);
        }
    }

    function test_8_UniSpentMaxLimit_And_UnprofitablePreFundedBurnGuard() public {
        vm.deal(address(this), 20 ether);
        IWETH9(BASE_WETH).deposit{value: 15 ether}();
        (bool ok1,) = BASE_WETH.call(abi.encodeWithSelector(0xa9059cbb, address(exec), 15 ether));
        require(ok1);

        MizanZeroCapUnlockExecutor.UniSourceLeg[] memory prepLegs = new MizanZeroCapUnlockExecutor.UniSourceLeg[](2);
        prepLegs[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth30bp, zeroForOne: true, exactUniOut: 800 ether, payToken: BASE_WETH
        });
        prepLegs[1] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: v3UniWeth100bp, zeroForOne: true, exactUniOut: 1200 ether, payToken: BASE_WETH
        });
        uint256 wBefore = IERC20(BASE_WETH).balanceOf(address(exec));
        exec.executeMultiVenueUniSplit(prepLegs);
        uint256 uniCostWeth = wBefore - IERC20(BASE_WETH).balanceOf(address(exec));
        require(IERC20(BASE_UNI).balanceOf(address(exec)) == 2000 ether, "Pre-fund 2000 UNI failed");

        // Fund TokenJar so total TokenJar WETH remains strictly LESS than expectedCost + minProfitWeth
        uint256 jarWethBefore = IERC20(BASE_WETH).balanceOf(BASE_TOKEN_JAR);
        uint256 underfundedJar = uniCostWeth > 0.50 ether ? uniCostWeth - 0.50 ether : 0;
        if (underfundedJar > 0) {
            vm.deal(address(this), underfundedJar + 1 ether);
            IWETH9(BASE_WETH).deposit{value: underfundedJar}();
            (bool ok2,) = BASE_WETH.call(abi.encodeWithSelector(0xa9059cbb, BASE_TOKEN_JAR, underfundedJar));
            require(ok2);
        }

        address[] memory goodAssets = new address[](1);
        goodAssets[0] = BASE_WETH;

        // (A) Exceeding maxUniSpent (1000 while 2000 UNI burned) MUST revert MaxUniSpentExceeded
        uint256 snap = vm.snapshotState();
        MizanZeroCapUnlockExecutor.FirepitKnapsackParams memory pCap;
        pCap.releaseAssets = goodAssets;
        pCap.maxUniSpent = 1000 ether;
        vm.expectRevert(
            abi.encodeWithSelector(MizanZeroCapUnlockExecutor.MaxUniSpentExceeded.selector, 2000 ether, 1000 ether)
        );
        exec.executeBaseFirepitKnapsackSweep(pCap);
        vm.revertToState(snap);

        // (B) Unprofitable pre-funded UNI burn MUST revert ZeroCapitalProfitInsufficient
        MizanZeroCapUnlockExecutor.FirepitKnapsackParams memory pLoss;
        pLoss.releaseAssets = goodAssets;
        pLoss.maxUniSpent = 2000 ether;
        pLoss.expectedUniCostWeth = uniCostWeth + jarWethBefore;
        pLoss.minProfitWeth = 0.01 ether;

        vm.expectPartialRevert(MizanZeroCapUnlockExecutor.ZeroCapitalProfitInsufficient.selector);
        exec.executeBaseFirepitKnapsackSweep(pLoss);
    }
}
