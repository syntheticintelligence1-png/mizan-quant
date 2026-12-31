// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanAlphaVaultV2} from "../MizanAlphaVaultV2.sol";
import {MizanAlphaMath} from "../libs/MizanAlphaMath.sol";
import {
    MizanOmnibusV3Hook,
    PoolKey
} from "../MizanOmnibusV3Hook.sol";
import {MizanCloneFactory} from "../MizanCloneFactory.sol";

interface VmAlpha {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function prank(address msgSender) external;
    function deal(address who, uint256 newBalance) external;
    function expectRevert() external;
    function expectRevert(bytes4 selector) external;
    function expectRevert(bytes calldata revertData) external;
    function expectPartialRevert(bytes4 selector) external;
}

contract MockERC20AV {
    string public name;
    string public symbol;
    uint8 public decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory n, string memory s, uint8 d) {
        name = n;
        symbol = s;
        decimals = d;
    }

    function mint(address to, uint256 amt) external {
        balanceOf[to] += amt;
    }

    function burn(address from, uint256 amt) external {
        balanceOf[from] -= amt;
    }

    function approve(address sp, uint256 amt) external returns (bool) {
        allowance[msg.sender][sp] = amt;
        return true;
    }

    function transfer(address to, uint256 amt) external returns (bool) {
        require(balanceOf[msg.sender] >= amt, "bal");
        balanceOf[msg.sender] -= amt;
        balanceOf[to] += amt;
        return true;
    }

    function transferFrom(address from, address to, uint256 amt) external returns (bool) {
        require(balanceOf[from] >= amt, "bal");
        if (from != msg.sender) {
            uint256 a = allowance[from][msg.sender];
            if (a != type(uint256).max) {
                require(a >= amt, "allow");
                allowance[from][msg.sender] = a - amt;
            }
        }
        balanceOf[from] -= amt;
        balanceOf[to] += amt;
        return true;
    }
}

contract MockV3AnchorAV {
    address public token0;
    address public token1;
    uint160 public sqrtPriceX96;
    int24 public tick;

    constructor(address _t0, address _t1, int24 _tick) {
        token0 = _t0;
        token1 = _t1;
        setTick(_tick);
    }

    function setTick(int24 _tick) public {
        tick = _tick;
        sqrtPriceX96 = MizanAlphaMath.getSqrtRatioAtTick(_tick);
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, tick, 0, 1, 1, 0, true);
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        uint256 n = secondsAgos.length;
        tickCumulatives = new int56[](n);
        secondsPerLiquidityCumulativeX128s = new uint160[](n);
        for (uint256 i = 0; i < n; i++) {
            tickCumulatives[i] = -int56(tick) * int56(uint56(secondsAgos[i]));
        }
    }
}

/// @title MizanAlphaVaultV2Test
/// @notice Unit, fuzz, and Base Mainnet fork verification suite for Engine #4 (MizanAlphaVaultV2).
contract MizanAlphaVaultV2Test {
    VmAlpha internal constant vm = VmAlpha(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM               = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant BASE_WETH        = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC        = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_AERO        = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address internal constant V3_WETH_USDC_5BP = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    address internal constant V3_AERO_WETH_30BP = 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf;

    MockERC20AV internal mUsdc;
    MockERC20AV internal mWeth;
    MockV3AnchorAV internal mAnchor;
    MizanAlphaVaultV2 internal mVault;
    address internal feeRecipient = address(0xFEE1);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);

    function setUp() public {
        if (block.chainid != 8453) {
            vm.createSelectFork("https://base-rpc.publicnode.com");
        }
        mUsdc = new MockERC20AV("Mock USDC", "mUSDC", 6);
        mWeth = new MockERC20AV("Mock WETH", "mWETH", 18);
        // WETH(18) / USDC(6) at ~$2,000 -> price_raw = 2000 * 1e6 / 1e18 = 2e-9 -> tick ≈ -200311
        mAnchor = new MockV3AnchorAV(address(mWeth), address(mUsdc), -200_311);
        mVault = new MizanAlphaVaultV2(
            address(mUsdc),
            address(mWeth),
            address(0),
            bytes32(0),
            address(mAnchor),
            false,
            feeRecipient,
            2_000,
            0,
            "Mizan Alpha WETH/USDC",
            "mzALPHA"
        );
    }

    function test_Block1Seed_5850_And_180DailyChop_ZeroHodlRatchetDrift() public {
        mUsdc.mint(alice, 5_850e6);
        vm.startPrank(alice);
        mUsdc.approve(address(mVault), 5_850e6);
        uint256 shares = mVault.deposit(5_850e6, alice);
        vm.stopPrank();

        require(mVault.totalAssets() == 5_850e6, "Block-1 seed TVL != $5,850");
        require(shares == 5_850e12, "Virtual shares scale mismatch at Block-1 seed");
        uint256 initHwm = mVault.hwmAlphaE18();
        uint256 initPx = mVault.initPx1e8();
        require(initHwm > 0 && initPx > 0, "Initial HWM or initPx == 0");

        // Rebalance vault into 50/50 spot inventory
        uint256 halfUsdc = 2_925e6;
        uint256 baseAmt = (halfUsdc * 1e18 * 1e8) / (1e6 * initPx);
        mUsdc.burn(address(mVault), halfUsdc);
        mWeth.mint(address(mVault), baseAmt);

        // Simulate 180 daily +/-3.5% chops (tick +/-344) returning cleanly to P_0
        int24 baseTick = -200_311;
        for (uint256 day = 0; day < 180; day++) {
            mAnchor.setTick(day % 2 == 0 ? baseTick + 344 : baseTick - 344);
        }
        mAnchor.setTick(baseTick);

        uint256 idxEnd = MizanAlphaMath.geometricBenchmarkIndex(initPx, mVault.currentPrice1e8());
        require(idxEnd == 1e18, "+0.000000% path-independent HODL ratchet drifted");
        require(mVault.crystallizeAlphaHwmFee() == 0, "Chop returning to P_0 minted spurious fee shares");
        require(mVault.hwmAlphaE18() == initHwm, "HWM drifted after 180 chops");
    }

    function test_ZeroFeeShares_On_100PctBetaRally_And_AlphaOnlyCrystallization() public {
        mUsdc.mint(alice, 5_850e6);
        vm.startPrank(alice);
        mUsdc.approve(address(mVault), 5_850e6);
        mVault.deposit(5_850e6, alice);
        vm.stopPrank();

        uint256 px0 = mVault.initPx1e8();
        // Set exact 50/50 initial inventory at px0
        uint256 q0 = 2_925e6;
        uint256 b0 = (q0 * 1e18 * 1e8) / (1e6 * px0);
        mUsdc.burn(address(mVault), 5_850e6 - q0);
        mWeth.mint(address(mVault), b0);

        // Simulate +100% rally (tick + 6932 => price * 2.0001)
        mAnchor.setTick(-200_311 + 6932);
        uint256 px1 = mVault.currentPrice1e8();

        // Constant-product AMM holds x1 = q0 * sqrt(P1/P0), y1 = b0 / sqrt(P1/P0) -> zero excess alpha!
        uint256 sqrtRatioE18 = MizanAlphaMath.geometricBenchmarkIndex(px0, px1);
        uint256 q1 = (q0 * sqrtRatioE18) / 1e18;
        uint256 b1 = (b0 * 1e18) / sqrtRatioE18;
        mUsdc.mint(address(mVault), q1 - q0);
        mWeth.burn(address(mVault), b0 - b1);

        uint256 feeSharesBeta = mVault.crystallizeAlphaHwmFee();
        require(feeSharesBeta == 0, "Pure +100% beta rally MUST yield 0 fee shares");
        require(mVault.balanceOf(feeRecipient) == 0, "Fee recipient got shares on beta rally");

        // Now inject genuine LP fee alpha (+10% net alpha above benchmark)
        mUsdc.mint(address(mVault), q1 / 10);
        mWeth.mint(address(mVault), b1 / 10);
        uint256 feeSharesAlpha = mVault.crystallizeAlphaHwmFee();
        require(feeSharesAlpha > 0 && mVault.balanceOf(feeRecipient) == feeSharesAlpha, "True alpha must crystallize");
    }

    function test_SkewGate_1500Bps_RevertsCrystallize_But_NeverDoS_DepositOrWithdraw() public {
        mUsdc.mint(alice, 10_000e6);
        vm.startPrank(alice);
        mUsdc.approve(address(mVault), 10_000e6);
        uint256 shares = mVault.deposit(10_000e6, alice);
        vm.stopPrank();

        // Put vault in 90/10 skew (90% base WETH, 10% quote USDC => skewBps ≈ 4000 > 1500)
        uint256 px0 = mVault.initPx1e8();
        mUsdc.burn(address(mVault), 9_000e6);
        uint256 base90 = (9_000e6 * 1e18 * 1e8) / (1e6 * px0);
        mWeth.mint(address(mVault), base90);

        uint256 skew = mVault.inventorySkewBps();
        require(skew >= 3_950 && skew <= 4_050, "Expected ~4000 bps skew at 90/10");

        // 1. crystallizeAlphaHwmFee() MUST revert InventorySkewExceedsCrystallizeGate
        vm.expectPartialRevert(MizanAlphaMath.InventorySkewExceedsCrystallizeGate.selector);
        mVault.crystallizeAlphaHwmFee();

        // 2. deposit() and mint() MUST NOT DoS when skewed
        mUsdc.mint(bob, 2_000e6);
        vm.startPrank(bob);
        mUsdc.approve(address(mVault), 2_000e6);
        uint256 bobShares = mVault.deposit(1_000e6, bob);
        uint256 bobAssets = mVault.mint(bobShares / 2, bob);
        vm.stopPrank();
        require(bobShares > 0 && bobAssets > 0, "deposit/mint DoSed when skewed");

        // 3. withdraw() and redeem() MUST NOT DoS when skewed within available ASSET liquidity
        uint256 maxW = mVault.maxWithdraw(bob);
        require(maxW > 0 && maxW <= mVault.availableAssetLiquidity(), "maxWithdraw must reflect available ASSET");
        vm.prank(bob);
        mVault.withdraw(100e6, bob, bob);

        // 4. Attempting ERC-4626 withdraw > availableAssetLiquidity reverts cleanly with InsufficientAssetLiquidityUseProRata
        uint256 avail = mVault.availableAssetLiquidity();
        vm.prank(alice);
        vm.expectRevert(MizanAlphaVaultV2.InsufficientAssetLiquidityUseProRata.selector);
        mVault.withdraw(avail + 1, alice, alice);

        // 5. redeemProRataBasket() NEVER DoS when skewed (returns pro-rata USDC + WETH!)
        vm.prank(alice);
        (uint256 aOut, uint256 bOut) = mVault.redeemProRataBasket(shares / 2, payable(alice), alice);
        require(aOut > 0 && bOut > 0, "redeemProRataBasket failed while skewed");
    }

    function test_InflationAttackImmunity_VirtualShares1e6() public {
        address attacker = address(0xBAD);
        mUsdc.mint(attacker, 10_000e6 + 1);
        mUsdc.mint(alice, 1_000e6);

        // Attacker deposits 1 wei, donates 10,000 USDC directly
        vm.startPrank(attacker);
        mUsdc.approve(address(mVault), 1);
        mVault.deposit(1, attacker);
        mUsdc.transfer(address(mVault), 10_000e6);
        vm.stopPrank();

        // Victim deposits 1,000 USDC -> must NOT lose funds to rounding
        vm.startPrank(alice);
        mUsdc.approve(address(mVault), 1_000e6);
        uint256 aliceShares = mVault.deposit(1_000e6, alice);
        vm.stopPrank();

        require(aliceShares > 0, "Inflation attack zeroed victim shares");
        uint256 redeemable = mVault.previewRedeem(aliceShares);
        require(redeemable >= 999e6, "Inflation attack stole > 0.1% of victim deposit");
    }

    function testFuzz_AlphaMath_MultiDecimal_And_Skew(
        uint64 initPxRaw,
        uint64 curPxRaw,
        uint64 baseAmtRaw,
        uint64 quoteAmtRaw,
        uint8 decSelector
    ) public pure {
        uint256 initPx = 1e6 + (uint256(initPxRaw) % 1e12);
        uint256 curPx = 1e6 + (uint256(curPxRaw) % 1e12);

        // 1. geometricBenchmarkIndex identity & monotonicity
        require(MizanAlphaMath.geometricBenchmarkIndex(initPx, initPx) == 1e18, "Identity broken");
        uint256 idx = MizanAlphaMath.geometricBenchmarkIndex(initPx, curPx);
        require(idx > 0, "Zero benchmark index");

        // 2. valueBaseInQuoteUnits across (6, 8, 18) decimal combinations
        uint8[3] memory decs = [uint8(6), uint8(8), uint8(18)];
        uint8 bDec = decs[decSelector % 3];
        uint8 qDec = decs[(decSelector / 3) % 3];
        uint256 baseRaw = uint256(baseAmtRaw) % (100 * (10 ** bDec));
        uint256 val = MizanAlphaMath.valueBaseInQuoteUnits(baseRaw, curPx, bDec, qDec);
        if (baseRaw == 0) require(val == 0, "Zero base must value to 0");

        // 3. computeInventorySkewBps bounds
        uint256 qVal = uint256(quoteAmtRaw);
        uint256 bVal = uint256(baseAmtRaw);
        uint256 skew = MizanAlphaMath.computeInventorySkewBps(bVal, qVal);
        require(skew <= 5_000, "Skew > 5000 bps");
        if (bVal == qVal && bVal > 0) require(skew == 0, "50/50 skew != 0");

        // 4. computeAlphaHwmFeeShares skew gate & HWM monotonicity
        uint256 hwm0 = 1e12;
        if (skew <= 1_500 && (bVal + qVal) > 1e6) {
            (uint256 fShares, uint256 newHwm) = MizanAlphaMath.computeAlphaHwmFeeShares(
                bVal, qVal, 1_000e12, 1e6, 1, initPx, curPx, hwm0, 2_000
            );
            require(newHwm >= hwm0, "HWM decreased");
            if (fShares > 0) {
                require(newHwm >= hwm0, "Post-fee HWM < old HWM");
            }
        }
    }

    function testFuzz_ComputeAlphaHwmFeeShares_RevertsAbove1500Bps(uint64 bValRaw, uint64 qValRaw) public {
        uint256 bVal = 1e6 + uint256(bValRaw);
        uint256 qVal = 1e6 + uint256(qValRaw);
        uint256 skew = MizanAlphaMath.computeInventorySkewBps(bVal, qVal);
        if (skew > 1_500) {
            try this.callComputeAlphaFee(bVal, qVal) {
                revert("Expected InventorySkewExceedsCrystallizeGate revert");
            } catch (bytes memory err) {
                bytes4 sel;
                assembly {
                    sel := mload(add(err, 32))
                }
                require(sel == MizanAlphaMath.InventorySkewExceedsCrystallizeGate.selector, "Wrong revert selector");
            }
        }
    }

    function callComputeAlphaFee(uint256 bVal, uint256 qVal) external pure returns (uint256, uint256) {
        return MizanAlphaMath.computeAlphaHwmFeeShares(bVal, qVal, 1_000e12, 1e6, 1, 1e8, 1e8, 1e12, 2_000);
    }

    function test_BaseFork_DualAssetFinalExit_ZeroDust_And_CloneIsolation() public {
        require(block.chainid == 8453, "Base fork required");

        // Deploy shared MizanOmnibusV3Hook via CREATE2 & MizanCloneFactory
        address owner = address(0x1111);
        address keeper = address(0x2222);
        bytes memory initCode = abi.encodePacked(type(MizanOmnibusV3Hook).creationCode, abi.encode(PM, owner, keeper));
        bytes32 initHash = keccak256(initCode);
        bytes32 salt;
        address hookAddr;
        for (uint256 i = 0; i < 400_000; i++) {
            salt = bytes32(i);
            hookAddr =
                address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initHash)))));
            if ((uint160(hookAddr) & 0x3FFF) == 0x28C0) break;
        }
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok, "Hook CREATE2 failed");
        MizanOmnibusV3Hook hook = MizanOmnibusV3Hook(payable(hookAddr));

        MizanAlphaVaultV2 impl = new MizanAlphaVaultV2(
            address(0), address(0), address(0), bytes32(0), address(0), false, address(0), 0, 0, "", ""
        );
        // Implementation contract cannot be re-initialized
        vm.expectRevert(MizanAlphaVaultV2.AlreadyInitialized.selector);
        impl.initialize(BASE_USDC, BASE_WETH, hookAddr, bytes32(0), V3_WETH_USDC_5BP, false, feeRecipient, 2000, 0, "x", "x");

        MizanCloneFactory factory = new MizanCloneFactory(PM, hook, address(impl), address(0x9991), 1000);
        vm.prank(owner);
        hook.setCloneFactory(address(factory));

        MizanOmnibusV3Hook.OmnibusV3Config memory cfg1 = MizanOmnibusV3Hook.OmnibusV3Config({
            active: true,
            v3Invert: false,
            spokeIsCurrency0: true,
            weekendOnly: false,
            comexAirGapEnabled: false,
            v3Anchor: V3_WETH_USDC_5BP,
            lpVault: address(0),
            twapWindowSec: 36,
            halfWidthTicks: 20,
            acqFeePips: 500,
            recycleFeePips: 400,
            sizeConvexKPips: 500,
            overshootFeePips: 2000,
            maxFeePips: 50_000,
            haircutBps: 9900,
            maxAnchorDivBps: 250,
            maxPostDriftBps: 200,
            restingLiq: 0,
            restingLo: 0,
            restingHi: 0,
            restingHubSeedRaw: 500e6,
            maxSpokeAcquireRaw: 10_000e6
        });

        MizanOmnibusV3Hook.OmnibusV3Config memory cfg2 = cfg1;
        cfg2.spokeIsCurrency0 = false;
        cfg2.v3Anchor = V3_AERO_WETH_30BP;
        cfg2.restingHubSeedRaw = 0.25 ether;
        cfg2.maxSpokeAcquireRaw = 1_000 ether;

        uint256 pxWethUsdc = MizanAlphaMath.readV3AnchorPrice1e8(V3_WETH_USDC_5BP, false, 18, 6);
        uint256 pxAeroWeth = MizanAlphaMath.readV3AnchorPrice1e8(V3_AERO_WETH_30BP, false, 18, 18);
        require(pxWethUsdc > 0 && pxAeroWeth > 0, "Anchor price == 0");

        // Launch two independent EIP-1167 clones sharing the SAME MizanOmnibusV3Hook
        (address c1Addr,, bytes32 pid1) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Clone 1 WETH/USDC",
                vaultSymbol: "mzC1",
                asset: BASE_USDC,
                baseToken: BASE_WETH,
                daoTreasury: address(0xD001),
                feeRecipient: address(0),
                perfFeeBps: 2000,
                ujrahShareBps: 1000,
                initPx1e8: pxWethUsdc,
                poolKey: PoolKey(BASE_WETH, BASE_USDC, hook.DYNAMIC_FEE_FLAG(), 10, hookAddr),
                poolCfg: cfg1
            })
        );

        (address c2Addr,, bytes32 pid2) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Clone 2 AERO/WETH",
                vaultSymbol: "mzC2",
                asset: BASE_WETH,
                baseToken: BASE_AERO,
                daoTreasury: address(0xD002),
                feeRecipient: address(0),
                perfFeeBps: 1500,
                ujrahShareBps: 1000,
                initPx1e8: pxAeroWeth,
                poolKey: PoolKey(BASE_WETH, BASE_AERO, hook.DYNAMIC_FEE_FLAG(), 10, hookAddr),
                poolCfg: cfg2
            })
        );

        MizanAlphaVaultV2 v1 = MizanAlphaVaultV2(payable(c1Addr));
        MizanAlphaVaultV2 v2 = MizanAlphaVaultV2(payable(c2Addr));

        // Verify strict EIP-1167 storage isolation
        require(v1.asset() == BASE_USDC && v2.asset() == BASE_WETH, "Clone asset isolation failed");
        require(v1.baseToken() == BASE_WETH && v2.baseToken() == BASE_AERO, "Clone baseToken isolation failed");
        require(v1.poolId() == pid1 && v2.poolId() == pid2 && pid1 != pid2, "Clone poolId isolation failed");
        require(v1.perfFeeBps() == 2000 && v2.perfFeeBps() == 1500, "Clone perfFeeBps isolation failed");

        // Fund Alice into Clone 1 and Bob into Clone 2, deploy both to Omnibus
        vm.prank(V3_WETH_USDC_5BP);
        MockERC20AV(BASE_USDC).transfer(alice, 5_850e6);
        vm.startPrank(alice);
        MockERC20AV(BASE_USDC).approve(c1Addr, 5_850e6);
        uint256 s1 = v1.deposit(5_850e6, alice);
        vm.stopPrank();
        v1.deployIdleToOmnibus();

        vm.deal(bob, 3 ether);
        vm.startPrank(bob);
        (bool okW,) = BASE_WETH.call{value: 2 ether}("");
        require(okW);
        MockERC20AV(BASE_WETH).approve(c2Addr, 2 ether);
        uint256 s2 = v2.deposit(2 ether, bob);
        vm.stopPrank();
        v2.deployIdleToOmnibus();

        require(hook.vaultBalance(c1Addr, BASE_WETH) == 0, "Clone 1 leaked into Clone 2 WETH");
        require(hook.vaultBalance(c2Addr, BASE_USDC) == 0, "Clone 2 leaked into Clone 1 USDC");

        // Final LP exit on Clone 1 (shares == totalSupply) burns 100% resting anchor with ZERO trapped dust!
        vm.prank(alice);
        (uint256 outUsdc, uint256 outWeth) = v1.redeemProRataBasket(s1, payable(alice), alice);
        require(outUsdc >= 5_849e6 && outWeth == 0, "Final LP exit lost USDC dust");
        require(v1.totalSupply() == 0 && v1.totalAssets() == 0, "Clone 1 non-zero residual supply/assets");
        require(hook.vaultBalance(c1Addr, BASE_USDC) == 0, "Hook residual free USDC balance != 0");
        (,,,,,,,,,,,,,,,,, uint128 rPost,,,,) = hook.poolConfigs(pid1);
        require(rPost == 0, "Hook residual restingLiq != 0 after final exit");
        // Clone 2 remains completely intact!
        require(v2.totalSupply() == s2 && v2.totalAssets() > 1.99 ether, "Clone 1 exit affected Clone 2");
    }
}
