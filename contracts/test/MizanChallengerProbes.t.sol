// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    MizanOmnibusV3Hook,
    PoolKey,
    SwapParams,
    ModifyLiquidityParams
} from "../MizanOmnibusV3Hook.sol";
import {
    MizanCloneFactory,
    MizanPOLTaxDiversionSplitter
} from "../MizanCloneFactory.sol";
import {MizanZeroCapUnlockExecutor} from "../MizanZeroCapUnlockExecutor.sol";
import {MizanAlphaVaultV2} from "../MizanAlphaVaultV2.sol";
import {MizanAlphaMath} from "../libs/MizanAlphaMath.sol";
import {ERC4626} from "../libs/ERC4626.sol";

interface VmChallenger {
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function deal(address who, uint256 newBalance) external;
    function warp(uint256 newTimestamp) external;
    function getCode(string calldata artifactPath) external view returns (bytes memory);
    function expectRevert() external;
    function expectRevert(bytes4 selector) external;
    function expectRevert(bytes calldata revertData) external;
    function expectPartialRevert(bytes4 selector) external;
}

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IUnlockCBC {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

interface IHookCBC {
    function beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96) external returns (bytes4);
    function beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) external returns (bytes4);
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (bytes4, int256, uint24);
    function afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        int256 delta,
        bytes calldata hookData
    ) external returns (bytes4, int128);
}

contract MockERC20CP {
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

    function transfer(address to, uint256 amt) external virtual returns (bool) {
        require(balanceOf[msg.sender] >= amt, "bal");
        balanceOf[msg.sender] -= amt;
        balanceOf[to] += amt;
        return true;
    }

    function transferFrom(address from, address to, uint256 amt) external virtual returns (bool) {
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

/// @notice Malicious ERC-20 that attempts `TSLOT_LOCK` reentrancy inside `transferFrom` and `transfer`.
contract MaliciousReenteringERC20CP is MockERC20CP {
    address public targetVault;
    uint8 public attackMode; // 1 = reenter deposit in transferFrom, 2 = reenter redeemProRataBasket in transfer
    bool public armed;
    bytes public lastRevertData;

    constructor() MockERC20CP("Malicious", "MAL", 6) {}

    function arm(address _vault, uint8 _mode) external {
        targetVault = _vault;
        attackMode = _mode;
        armed = true;
        lastRevertData = "";
    }

    function transferFrom(address from, address to, uint256 amt) external override returns (bool) {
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

        if (armed && attackMode == 1 && msg.sender == targetVault) {
            armed = false;
            try MizanAlphaVaultV2(payable(targetVault)).deposit(1e6, from) {
                revert("reentrancy unexpectedly succeeded");
            } catch (bytes memory err) {
                lastRevertData = err;
            }
        }
        return true;
    }

    function transfer(address to, uint256 amt) external override returns (bool) {
        require(balanceOf[msg.sender] >= amt, "bal");
        balanceOf[msg.sender] -= amt;
        balanceOf[to] += amt;

        if (armed && attackMode == 2 && msg.sender == targetVault) {
            armed = false;
            try MizanAlphaVaultV2(payable(targetVault)).redeemProRataBasket(1, payable(to), to) {
                revert("reentrancy unexpectedly succeeded");
            } catch (bytes memory err) {
                lastRevertData = err;
            }
        }
        return true;
    }
}

contract MockV3AnchorCP {
    address public token0;
    address public token1;
    uint160 public sqrtPriceX96;
    int24 public tick;
    int24 public twapTickOverride;
    bool public useTwapOverride;

    constructor(address _t0, address _t1, int24 _tick) {
        token0 = _t0;
        token1 = _t1;
        setTick(_tick);
    }

    function setTick(int24 _tick) public {
        tick = _tick;
        sqrtPriceX96 = MizanAlphaMath.getSqrtRatioAtTick(_tick);
    }

    function setTwapTickOverride(int24 _twapTick, bool _enabled) external {
        twapTickOverride = _twapTick;
        useTwapOverride = _enabled;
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
        int24 effTick = useTwapOverride ? twapTickOverride : tick;
        for (uint256 i = 0; i < n; i++) {
            tickCumulatives[i] = -int56(effTick) * int56(uint56(secondsAgos[i]));
        }
    }
}

contract MockPoolManagerCP {
    uint256 internal constant Q96 = 1 << 96;
    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6));

    mapping(bytes32 => bytes32) public extSlots;
    mapping(address => mapping(uint256 => uint256)) public balanceOf;
    mapping(bytes32 => uint128) public poolLiquidity;

    int256 public lastBeforeSwapDelta;
    uint24 public lastBeforeSwapFeeFlag;

    receive() external payable {}

    function extsload(bytes32 slot) external view returns (bytes32) {
        return extSlots[slot];
    }

    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick) {
        bytes32 pid = keccak256(abi.encode(key));
        if (key.hooks != address(0)) {
            IHookCBC(key.hooks).beforeInitialize(msg.sender, key, sqrtPriceX96);
        }
        tick = _getTickAtSqrtRatio(sqrtPriceX96);
        bytes32 stateSlot = keccak256(abi.encodePacked(pid, POOLS_SLOT));
        extSlots[stateSlot] = bytes32(uint256(sqrtPriceX96) | (uint256(uint24(tick)) << 160));
    }

    function unlock(bytes calldata data) external returns (bytes memory) {
        return IUnlockCBC(msg.sender).unlockCallback(data);
    }

    function sync(address) external {}

    function settle() external payable returns (uint256 paid) {
        return msg.value;
    }

    function take(address currency, address to, uint256 amount) external {
        if (currency == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "eth take");
        } else {
            require(IERC20Min(currency).transfer(to, amount), "erc20 take");
        }
    }

    function mint(address to, uint256 id, uint256 amount) external {
        balanceOf[to][id] += amount;
    }

    function burn(address from, uint256 id, uint256 amount) external {
        require(balanceOf[from][id] >= amount, "6909 burn");
        balanceOf[from][id] -= amount;
    }

    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued)
    {
        if (params.liquidityDelta > 0 && key.hooks != address(0)) {
            IHookCBC(key.hooks).beforeAddLiquidity(msg.sender, key, params, hookData);
        }
        bytes32 pid = keccak256(abi.encode(key));
        bytes32 word = extSlots[keccak256(abi.encodePacked(pid, POOLS_SLOT))];
        uint160 curSp = uint160(uint256(word));
        int24 curTick = int24(int256(uint256(word) >> 160));

        uint160 sa = MizanAlphaMath.getSqrtRatioAtTick(params.tickLower);
        uint160 sb = MizanAlphaMath.getSqrtRatioAtTick(params.tickUpper);

        uint256 absLiq = params.liquidityDelta >= 0
            ? uint256(params.liquidityDelta)
            : uint256(-params.liquidityDelta);
        bool roundUp = params.liquidityDelta > 0;

        uint256 amt0;
        uint256 amt1;
        if (curSp <= sa) {
            amt0 = _amount0Delta(sa, sb, absLiq, roundUp);
        } else if (curSp < sb) {
            amt0 = _amount0Delta(curSp, sb, absLiq, roundUp);
            amt1 = _amount1Delta(sa, curSp, absLiq, roundUp);
        } else {
            amt1 = _amount1Delta(sa, sb, absLiq, roundUp);
        }

        if (params.tickLower <= curTick && curTick < params.tickUpper) {
            if (params.liquidityDelta > 0) poolLiquidity[pid] += uint128(absLiq);
            else poolLiquidity[pid] -= uint128(absLiq);
        }

        int128 d0 = params.liquidityDelta > 0 ? -int128(int256(amt0)) : int128(int256(amt0));
        int128 d1 = params.liquidityDelta > 0 ? -int128(int256(amt1)) : int128(int256(amt1));
        callerDelta = (int256(d0) << 128) | int256(uint256(uint128(d1)));
        feesAccrued = 0;
    }

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta)
    {
        if (key.hooks != address(0)) {
            (bytes4 sel, int256 bsDelta, uint24 feeFlag) =
                IHookCBC(key.hooks).beforeSwap(msg.sender, key, params, hookData);
            require(sel == IHookCBC.beforeSwap.selector, "bad beforeSwap");
            lastBeforeSwapDelta = bsDelta;
            lastBeforeSwapFeeFlag = feeFlag;
        }

        bytes32 pid = keccak256(abi.encode(key));
        if (msg.sender == key.hooks) {
            int24 newTick = _getTickAtSqrtRatio(params.sqrtPriceLimitX96);
            bytes32 stateSlot = keccak256(abi.encodePacked(pid, POOLS_SLOT));
            extSlots[stateSlot] = bytes32(uint256(params.sqrtPriceLimitX96) | (uint256(uint24(newTick)) << 160));
        }

        if (key.hooks != address(0)) {
            IHookCBC(key.hooks).afterSwap(msg.sender, key, params, 0, hookData);
        }
        return 0;
    }

    function _amount0Delta(uint160 sa, uint160 sb, uint256 liq, bool roundUp) internal pure returns (uint256) {
        if (sa > sb) (sa, sb) = (sb, sa);
        uint256 num1 = liq << 96;
        uint256 num2 = uint256(sb) - uint256(sa);
        if (roundUp) {
            uint256 inner = _mulDivUp(num1, num2, uint256(sb));
            return (inner + uint256(sa) - 1) / uint256(sa);
        }
        return MizanAlphaMath.mulDivSafe(num1, num2, uint256(sb)) / uint256(sa);
    }

    function _amount1Delta(uint160 sa, uint160 sb, uint256 liq, bool roundUp) internal pure returns (uint256) {
        if (sa > sb) (sa, sb) = (sb, sa);
        if (roundUp) {
            return _mulDivUp(liq, uint256(sb) - uint256(sa), Q96);
        }
        return MizanAlphaMath.mulDivSafe(liq, uint256(sb) - uint256(sa), Q96);
    }

    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 z) {
        z = MizanAlphaMath.mulDivSafe(a, b, d);
        if (mulmod(a, b, d) > 0) z += 1;
    }

    function _getTickAtSqrtRatio(uint160 sqrtPriceX96) internal pure returns (int24) {
        int24 lo = -887272;
        int24 hi = 887272;
        while (lo < hi) {
            int24 mid = lo + ((hi - lo + 1) / 2);
            if (MizanAlphaMath.getSqrtRatioAtTick(mid) <= sqrtPriceX96) {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }
        return lo;
    }
}

contract HookSwapperCP {
    MockPoolManagerCP public immutable PM;

    constructor(MockPoolManagerCP _pm) {
        PM = _pm;
    }

    function doSwap(PoolKey memory key, SwapParams memory params) external returns (int256) {
        bytes memory res = PM.unlock(abi.encode(key, params));
        return abi.decode(res, (int256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(PM), "only PM");
        (PoolKey memory key, SwapParams memory params) = abi.decode(data, (PoolKey, SwapParams));
        int256 sd = PM.swap(key, params, "");
        return abi.encode(sd);
    }
}

contract ERC4626MulDivHarness is ERC4626 {
    function exposed_mulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return _mulDiv(a, b, d);
    }
}

contract AlphaMathHarness {
    function sqrt(uint256 y) external pure returns (uint256) {
        return MizanAlphaMath.sqrt(y);
    }

    function geometricBenchmarkIndex(uint256 initPx1e8, uint256 curPx1e8) external pure returns (uint256) {
        return MizanAlphaMath.geometricBenchmarkIndex(initPx1e8, curPx1e8);
    }

    function valueBaseInQuoteUnits(uint256 baseRaw, uint256 px1e8, uint8 baseDec, uint8 quoteDec)
        external
        pure
        returns (uint256)
    {
        return MizanAlphaMath.valueBaseInQuoteUnits(baseRaw, px1e8, baseDec, quoteDec);
    }

    function computeInventorySkewBps(uint256 baseValQuote, uint256 quoteValQuote) external pure returns (uint256) {
        return MizanAlphaMath.computeInventorySkewBps(baseValQuote, quoteValQuote);
    }
}

contract MockFirepitCP {
    function MAX_RELEASE_LENGTH() external pure returns (uint256) {
        return 20;
    }

    function threshold() external pure returns (uint256) {
        return 2000 ether;
    }

    function nonce() external pure returns (uint256) {
        return 1;
    }

    function TOKEN_JAR() external pure returns (address) {
        return address(0x1234);
    }

    function release(uint256, address[] calldata, address) external {}
}

contract SpoofCallerPoolCP {
    address public token0;
    address public token1;
    address public wrongSender;

    constructor(address _t0, address _t1, MizanZeroCapUnlockExecutor _exec) {
        token0 = _t0;
        token1 = _t1;
        wrongSender = address(new WrongSenderHelper(_exec));
    }

    function swap(address, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        WrongSenderHelper(wrongSender).spoof(data);
        return (0, 0);
    }
}

contract WrongSenderHelper {
    MizanZeroCapUnlockExecutor public exec;

    constructor(MizanZeroCapUnlockExecutor _exec) {
        exec = _exec;
    }

    function spoof(bytes calldata data) external {
        exec.uniswapV3SwapCallback(100, 0, data);
    }
}

/// @title MizanChallengerProbesTest
/// @notice Empirical Gate 2 Challenger probes: regression tests, boundary checks,
///         reentrancy probes, and Python-verified differential arithmetic checks.
contract MizanChallengerProbesTest {
    VmChallenger internal constant vm = VmChallenger(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant BASE_AAVE   = 0x63706e401c06ac8513145b7687A14804d17f814b;
    address internal constant BASE_MORPHO = 0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842;
    address internal constant BASE_CBETH  = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant BASE_WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address internal constant BASE_VVV    = 0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf;

    address internal constant OWNER  = address(0x1111);
    address internal constant KEEPER = address(0x2222);
    address internal constant ALICE  = address(0xA11CE);
    address internal constant BOB    = address(0xB0B);
    address internal constant FEE_RECIP = address(0xFEE1);

    ERC4626MulDivHarness internal fMulDivH;
    AlphaMathHarness internal fMathH;

    function setUp() public {
        fMulDivH = new ERC4626MulDivHarness();
        fMathH = new AlphaMathHarness();
    }

    function deployExternal(string calldata artifactPath, bytes calldata args) external returns (address deployed) {
        bytes memory code = abi.encodePacked(vm.getCode(artifactPath), args);
        assembly ("memory-safe") {
            deployed := create(0, add(code, 0x20), mload(code))
            if iszero(deployed) {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
    }

    function _deploy(string memory artifactPath, bytes memory args) internal returns (address deployed) {
        bytes memory code = abi.encodePacked(vm.getCode(artifactPath), args);
        assembly ("memory-safe") {
            deployed := create(0, add(code, 0x20), mload(code))
            if iszero(deployed) {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
    }

    function _deployVault(
        address asset_,
        address baseToken_,
        address hook_,
        bytes32 poolId_,
        address v3Anchor_,
        bool v3Invert_,
        address feeRecipient_,
        uint16 perfFeeBps_,
        uint256 initPx1e8_,
        string memory name_,
        string memory symbol_
    ) internal returns (MizanAlphaVaultV2) {
        address addr = _deploy(
            "MizanAlphaVaultV2.sol:MizanAlphaVaultV2",
            abi.encode(
                asset_, baseToken_, hook_, poolId_, v3Anchor_, v3Invert_, feeRecipient_, perfFeeBps_, initPx1e8_, name_, symbol_
            )
        );
        return MizanAlphaVaultV2(payable(addr));
    }

    function _deployHook(address pm, address owner_, address keeper_) internal returns (MizanOmnibusV3Hook) {
        return MizanOmnibusV3Hook(payable(_deploy("MizanOmnibusV3Hook.sol:MizanOmnibusV3Hook", abi.encode(pm, owner_, keeper_))));
    }

    function _deployFactory(address pm, MizanOmnibusV3Hook hook, address impl, address treasury, uint16 bps)
        internal
        returns (MizanCloneFactory)
    {
        return MizanCloneFactory(
            _deploy("MizanCloneFactory.sol:MizanCloneFactory", abi.encode(pm, hook, impl, treasury, bps))
        );
    }

    function _deployExec(
        address pm,
        address weth,
        address uni,
        address v3a,
        address v4a,
        address fp,
        address[] memory initToks
    ) internal returns (MizanZeroCapUnlockExecutor) {
        return MizanZeroCapUnlockExecutor(
            payable(
                _deploy(
                    "MizanZeroCapUnlockExecutor.sol:MizanZeroCapUnlockExecutor",
                    abi.encode(pm, weth, uni, v3a, v4a, fp, initToks)
                )
            )
        );
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  1. REGRESSION TEST FOR GATE 2 MEDIUM #1 (MizanAlphaVaultV2 HWM Monotonicity)
    // ═══════════════════════════════════════════════════════════════════════════

    function test_Regression_Med1_AlphaVault_HwmMonotonicity_AcrossFullRedemptionAndReentry() public {
        MockERC20CP usdc = new MockERC20CP("Mock USDC", "mUSDC", 6);
        MockERC20CP weth = new MockERC20CP("Mock WETH", "mWETH", 18);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(usdc), -200_311);

        MizanAlphaVaultV2 vault = _deployVault(
            address(usdc), address(weth), address(0), bytes32(0), address(anchor), false, FEE_RECIP, 2_000, 0, "Mizan Alpha", "mzA"
        );

        usdc.mint(ALICE, 5_850e6);
        vm.startPrank(ALICE);
        usdc.approve(address(vault), 5_850e6);
        uint256 aliceShares = vault.deposit(5_850e6, ALICE);
        vm.stopPrank();

        uint256 initHwm = vault.hwmAlphaE18();
        uint256 initPx = vault.initPx1e8();
        require(initHwm > 0 && initPx > 0, "initial HWM/px zero");

        uint256 q0 = 2_925e6;
        uint256 b0 = (q0 * 1e18 * 1e8) / (1e6 * initPx);
        usdc.burn(address(vault), 5_850e6 - q0);
        weth.mint(address(vault), b0);

        // Advance price ~2x (+6932 ticks -> indexE18 > 1e18) and simulate +25% LP alpha
        anchor.setTick(-200_311 + 6932);
        uint256 curPx = vault.currentPrice1e8();
        uint256 indexE18 = MizanAlphaMath.geometricBenchmarkIndex(initPx, curPx);
        require(indexE18 > 1e18, "expected indexE18 > 1e18 at 2x price");

        uint256 q1 = (q0 * indexE18) / 1e18;
        uint256 b1 = (b0 * 1e18) / indexE18;
        usdc.mint(address(vault), (q1 - q0) + (q1 / 4));
        weth.burn(address(vault), b0 - b1);
        weth.mint(address(vault), b1 / 4);

        uint256 feeShares = vault.crystallizeAlphaHwmFee();
        require(feeShares > 0, "expected crystallized fee shares");
        uint256 prevHwm = vault.hwmAlphaE18();
        require(prevHwm > initHwm, "expected HWM to rise above initial anchor");

        // Sole LP (+ fee recipient) redeem 100% of shares -> totalSupply == 0
        vm.prank(ALICE);
        vault.redeemProRataBasket(aliceShares, payable(ALICE), ALICE);
        vm.prank(FEE_RECIP);
        vault.redeemProRataBasket(feeShares, payable(FEE_RECIP), FEE_RECIP);

        require(vault.totalSupply() == 0, "totalSupply must be 0 after 100% exit");
        require(vault.totalAssets() == 0, "totalAssets must be 0 after 100% exit");

        // New LP deposits when supplyBefore == 0 at curPx > initPx1e8
        usdc.mint(BOB, 5_850e6);
        vm.startPrank(BOB);
        usdc.approve(address(vault), 5_850e6);
        vault.deposit(5_850e6, BOB);
        vm.stopPrank();

        require(vault.hwmAlphaE18() >= prevHwm, "REGRESSION: hwmAlphaE18 reset downward on supplyBefore == 0");
        require(vault.hwmAlphaE18() == prevHwm, "expected hwmAlphaE18 preserved exactly");
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  2. REGRESSION TEST FOR GATE 2 MEDIUM #2 (Non-Custodial Exit Under Pause)
    // ═══════════════════════════════════════════════════════════════════════════

    function test_Regression_Med2_OmnibusHook_NonCustodialExit_WhenPausedAndPoolInactive() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP usdc = new MockERC20CP("USD Coin", "USDC", 6);
        MockERC20CP weth = new MockERC20CP("Wrapped Ether", "WETH", 18);

        (address c0, address c1) = address(weth) < address(usdc)
            ? (address(weth), address(usdc))
            : (address(usdc), address(weth));
        bool spokeIsC0 = (c0 == address(weth));
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(usdc), -200_311);

        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);
        vm.startPrank(OWNER);
        hook.setHalalToken(address(usdc), true);
        hook.setHalalToken(address(weth), true);
        vm.stopPrank();

        MizanAlphaVaultV2 impl = _deployVault(
            address(0), address(0), address(0), bytes32(0), address(0), false, address(0), 0, 0, "", ""
        );
        MizanCloneFactory factory = _deployFactory(address(pm), hook, address(impl), address(0x9999), 1000);
        vm.prank(OWNER);
        hook.setCloneFactory(address(factory));

        MizanOmnibusV3Hook.OmnibusV3Config memory cfg = _defaultCfg(address(anchor), spokeIsC0, false, false);
        cfg.restingHubSeedRaw = 500e6;

        (address vaultAddr,, bytes32 pid) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Non-Custodial Test Vault",
                vaultSymbol: "mzNC",
                asset: address(usdc),
                baseToken: address(weth),
                daoTreasury: address(0xD001),
                feeRecipient: address(0),
                perfFeeBps: 2000,
                ujrahShareBps: 1000,
                initPx1e8: 2000e8,
                poolKey: PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook)),
                poolCfg: cfg
            })
        );

        MizanAlphaVaultV2 vault = MizanAlphaVaultV2(payable(vaultAddr));
        uint256 depositAmt = 5_850e6;
        usdc.mint(ALICE, depositAmt);
        vm.startPrank(ALICE);
        usdc.approve(vaultAddr, depositAmt);
        uint256 shares = vault.deposit(depositAmt, ALICE);
        vm.stopPrank();

        vault.deployIdleToOmnibus();
        (,,,,,,,,,,,,,,,,, uint128 rLiqBefore,,,,) = hook.poolConfigs(pid);
        require(rLiqBefore > 0, "expected resting anchor planted");

        // OWNER calls BOTH setPaused(true) AND setPoolActive(pid, false)
        vm.startPrank(OWNER);
        hook.setPaused(true);
        hook.setPoolActive(pid, false);
        vm.stopPrank();

        HookSwapperCP swapper = new HookSwapperCP(pm);
        PoolKey memory pk = PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        vm.expectRevert(MizanOmnibusV3Hook.Paused.selector);
        swapper.doSwap(pk, SwapParams(true, -1e6, 4295128740));

        vm.prank(OWNER);
        hook.setPaused(false);
        vm.expectRevert(MizanOmnibusV3Hook.PoolInactive.selector);
        swapper.doSwap(pk, SwapParams(true, -1e6, 4295128740));

        vm.prank(OWNER);
        hook.setPaused(true);

        // redeemProRataBasket -> withdrawAllVaultLiquidity STILL SUCCEEDS with 100% principal!
        vm.prank(ALICE);
        (uint256 assetOut, uint256 baseOut) = vault.redeemProRataBasket(shares, payable(ALICE), ALICE);

        require(assetOut >= depositAmt - 2 && assetOut <= depositAmt, "principal lost on non-custodial exit");
        require(usdc.balanceOf(ALICE) == assetOut, "Alice did not receive principal");
        require(baseOut == 0, "unexpected baseOut");
        (,,,,,,,,,,,,,,,,, uint128 rLiqAfter,,,,) = hook.poolConfigs(pid);
        require(rLiqAfter == 0, "restingLiq != 0 after withdrawAllVaultLiquidity");
        require(hook.vaultBalance(vaultAddr, address(usdc)) == 0, "residual hook vaultBalance");
        require(vault.totalSupply() == 0, "residual vault totalSupply");
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  3. BOUNDARY, REENTRANCY & SECURITY PROBES
    // ═══════════════════════════════════════════════════════════════════════════

    function test_Probe_AlphaVault_InitReplay_ImplementationAndClone() public {
        MockERC20CP usdc = new MockERC20CP("USD Coin", "USDC", 6);
        MockERC20CP weth = new MockERC20CP("Wrapped Ether", "WETH", 18);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(usdc), -200_311);
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);
        vm.startPrank(OWNER);
        hook.setHalalToken(address(usdc), true);
        hook.setHalalToken(address(weth), true);
        vm.stopPrank();

        MizanAlphaVaultV2 impl = _deployVault(
            address(0), address(0), address(0), bytes32(0), address(0), false, address(0), 0, 0, "", ""
        );
        vm.expectRevert(MizanAlphaVaultV2.AlreadyInitialized.selector);
        impl.initialize(
            address(usdc), address(weth), address(hook), bytes32(0), address(anchor), false, FEE_RECIP, 2000, 2000e8, "X", "X"
        );

        MizanCloneFactory factory = _deployFactory(address(pm), hook, address(impl), address(0x9999), 1000);
        vm.prank(OWNER);
        hook.setCloneFactory(address(factory));

        (address c0, address c1) = address(weth) < address(usdc)
            ? (address(weth), address(usdc))
            : (address(usdc), address(weth));
        (address cloneAddr,, bytes32 pid) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Clone",
                vaultSymbol: "CLN",
                asset: address(usdc),
                baseToken: address(weth),
                daoTreasury: address(0xD001),
                feeRecipient: address(0),
                perfFeeBps: 2000,
                ujrahShareBps: 1000,
                initPx1e8: 2000e8,
                poolKey: PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook)),
                poolCfg: _defaultCfg(address(anchor), c0 == address(weth), false, false)
            })
        );

        vm.expectRevert(MizanAlphaVaultV2.AlreadyInitialized.selector);
        MizanAlphaVaultV2(payable(cloneAddr)).initialize(
            address(usdc), address(weth), address(hook), pid, address(anchor), false, FEE_RECIP, 2000, 2000e8, "Hijack", "HJK"
        );
    }

    function test_Probe_AlphaVault_Reentrancy_DepositAndRedeemProRataBasket() public {
        MaliciousReenteringERC20CP malUsdc = new MaliciousReenteringERC20CP();
        MockERC20CP weth = new MockERC20CP("Wrapped Ether", "WETH", 18);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(malUsdc), -200_311);

        MizanAlphaVaultV2 vault = _deployVault(
            address(malUsdc), address(weth), address(0), bytes32(0), address(anchor), false, FEE_RECIP, 2_000, 2000e8, "Mal Vault", "mzMAL"
        );

        malUsdc.mint(ALICE, 100e6);
        vm.startPrank(ALICE);
        malUsdc.approve(address(vault), type(uint256).max);

        malUsdc.arm(address(vault), 1);
        uint256 shares = vault.deposit(10e6, ALICE);
        bytes memory err1 = malUsdc.lastRevertData();
        require(err1.length >= 4 && bytes4(err1) == MizanAlphaVaultV2.Reentrancy.selector, "deposit did not revert Reentrancy()");

        malUsdc.arm(address(vault), 2);
        vault.redeemProRataBasket(shares, payable(ALICE), ALICE);
        bytes memory err2 = malUsdc.lastRevertData();
        require(err2.length >= 4 && bytes4(err2) == MizanAlphaVaultV2.Reentrancy.selector, "redeemProRataBasket did not revert Reentrancy()");
        vm.stopPrank();
    }

    function test_Probe_CloneFactory_DuplicatePoolAndSplitterShareBpsBounds() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP usdc = new MockERC20CP("USD Coin", "USDC", 6);
        MockERC20CP weth = new MockERC20CP("Wrapped Ether", "WETH", 18);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(usdc), -200_311);
        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);
        vm.startPrank(OWNER);
        hook.setHalalToken(address(usdc), true);
        hook.setHalalToken(address(weth), true);
        vm.stopPrank();

        MizanAlphaVaultV2 impl = _deployVault(
            address(0), address(0), address(0), bytes32(0), address(0), false, address(0), 0, 0, "", ""
        );
        MizanCloneFactory factory = _deployFactory(address(pm), hook, address(impl), address(0x9999), 1000);
        vm.prank(OWNER);
        hook.setCloneFactory(address(factory));

        vm.expectRevert(MizanPOLTaxDiversionSplitter.InvalidParams.selector);
        this.deployExternal(
            "MizanCloneFactory.sol:MizanPOLTaxDiversionSplitter",
            abi.encode(address(0x9999), address(0xD001), uint16(2001))
        );

        address okSp = _deploy(
            "MizanCloneFactory.sol:MizanPOLTaxDiversionSplitter",
            abi.encode(address(0x9999), address(0xD001), uint16(2000))
        );
        require(MizanPOLTaxDiversionSplitter(okSp).MIZAN_SHARE_BPS() == 2000, "expected 2000 bps");

        (address c0, address c1) = address(weth) < address(usdc)
            ? (address(weth), address(usdc))
            : (address(usdc), address(weth));
        MizanCloneFactory.CloneLaunchParams memory p = MizanCloneFactory.CloneLaunchParams({
            vaultName: "Clone",
            vaultSymbol: "CLN",
            asset: address(usdc),
            baseToken: address(weth),
            daoTreasury: address(0xD001),
            feeRecipient: address(0),
            perfFeeBps: 2000,
            ujrahShareBps: 2001,
            initPx1e8: 2000e8,
            poolKey: PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook)),
            poolCfg: _defaultCfg(address(anchor), c0 == address(weth), false, false)
        });
        vm.expectRevert(MizanCloneFactory.InvalidLaunchParams.selector);
        factory.launchVaultClone(p);

        p.ujrahShareBps = 1000;
        factory.launchVaultClone(p);

        vm.expectRevert(MizanCloneFactory.PoolAlreadyLaunched.selector);
        factory.launchVaultClone(p);
    }

    function test_Probe_OmnibusHook_AmountMin_And_MaxFeePipsBounds() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP usdc = new MockERC20CP("USD Coin", "USDC", 6);
        MockERC20CP weth = new MockERC20CP("Wrapped Ether", "WETH", 18);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(usdc), -200_311);
        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);

        (address c0, address c1) = address(weth) < address(usdc)
            ? (address(weth), address(usdc))
            : (address(usdc), address(weth));
        PoolKey memory pk = PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));

        vm.startPrank(OWNER);
        hook.setHalalToken(address(usdc), true);
        hook.setHalalToken(address(weth), true);

        MizanOmnibusV3Hook.OmnibusV3Config memory badCfg = _defaultCfg(address(anchor), c0 == address(weth), false, false);
        badCfg.maxFeePips = 50_001;
        vm.expectRevert(MizanOmnibusV3Hook.InvalidConfig.selector);
        hook.registerPool(pk, badCfg);

        usdc.mint(OWNER, 10_000e6);
        weth.mint(OWNER, 10 ether);
        usdc.approve(address(hook), 10_000e6);
        weth.approve(address(hook), 10 ether);
        hook.depositOmnibus(address(usdc), 10_000e6);
        hook.depositOmnibus(address(weth), 10 ether);

        MizanOmnibusV3Hook.OmnibusV3Config memory okCfg = _defaultCfg(address(anchor), c0 == address(weth), false, false);
        okCfg.maxFeePips = 50_000;
        hook.registerPool(pk, okCfg);
        vm.stopPrank();

        HookSwapperCP swapper = new HookSwapperCP(pm);
        vm.expectRevert(MizanOmnibusV3Hook.InvalidConfig.selector);
        swapper.doSwap(pk, SwapParams(true, type(int256).min, 4295128740));

        // 3. Spot vs 36s-TWAP divergence > maxAnchorDivBps (250 bps) reverts AnchorDivergenceExceeded
        anchor.setTwapTickOverride(-200_311 - 500, true); // ~500 bps (> 250 bps)
        vm.expectPartialRevert(MizanOmnibusV3Hook.AnchorDivergenceExceeded.selector);
        swapper.doSwap(pk, SwapParams(true, -1e6, 4295128740));
    }

    function test_Probe_OmnibusHook_ExactDstUtcBoundaries() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP usdc = new MockERC20CP("USD Coin", "USDC", 6);
        MockERC20CP eurc = new MockERC20CP("Euro Coin", "EURC", 6);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(eurc), address(usdc), 953);
        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);

        (address c0, address c1) = address(eurc) < address(usdc)
            ? (address(eurc), address(usdc))
            : (address(usdc), address(eurc));
        PoolKey memory pk = PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));

        vm.startPrank(OWNER);
        hook.setHalalToken(address(usdc), true);
        hook.setHalalToken(address(eurc), true);
        usdc.mint(OWNER, 10_000e6);
        eurc.mint(OWNER, 10_000e6);
        usdc.approve(address(hook), 10_000e6);
        eurc.approve(address(hook), 10_000e6);
        hook.depositOmnibus(address(usdc), 10_000e6);
        hook.depositOmnibus(address(eurc), 10_000e6);

        hook.registerPool(pk, _defaultCfg(address(anchor), c0 == address(eurc), false, true));
        vm.stopPrank();

        HookSwapperCP swapper = new HookSwapperCP(pm);
        uint256 mon00 = 345_600; // 1970-01-05 00:00:00 UTC

        // Sun 21:44:59 UTC -> sow = 596_699 -> ALLOWED
        vm.warp(mon00 + 596_699);
        require(hook.currentSecOfWeek() == 596_699, "bad sow Sun 21:44:59");
        swapper.doSwap(pk, SwapParams(true, -100e6, 4295128740));
        require(pm.lastBeforeSwapDelta() == 0, "non-zero BeforeSwapDelta");

        // Sun 21:45:00 UTC -> sow = 596_700 -> BLOCKED
        vm.warp(mon00 + 596_700);
        require(hook.currentSecOfWeek() == 596_700, "bad sow Sun 21:45:00");
        vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.ComexReopenAirGapActive.selector, 596_700));
        swapper.doSwap(pk, SwapParams(true, -100e6, 4295128740));

        // Mon 00:59:59 UTC -> sow = 3_599 -> BLOCKED
        vm.warp(mon00 + 604_800 + 3_599);
        require(hook.currentSecOfWeek() == 3_599, "bad sow Mon 00:59:59");
        vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.ComexReopenAirGapActive.selector, 3_599));
        swapper.doSwap(pk, SwapParams(true, -100e6, 4295128740));

        // Mon 01:00:00 UTC -> sow = 3_600 -> ALLOWED
        vm.warp(mon00 + 604_800 + 3_600);
        require(hook.currentSecOfWeek() == 3_600, "bad sow Mon 01:00:00");
        swapper.doSwap(pk, SwapParams(true, -100e6, 4295128740));
        require(pm.lastBeforeSwapDelta() == 0, "non-zero BeforeSwapDelta");

        // Weekend-only pool checks (Fri 20:59:59 vs Fri 21:00:00 vs Mon 01:00:00)
        PoolKey memory pkWeekend = PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 60, address(hook));
        vm.prank(OWNER);
        hook.registerPool(pkWeekend, _defaultCfg(address(anchor), c0 == address(eurc), true, true));

        vm.warp(mon00 + 421_199);
        vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.WeekendWindowClosed.selector, 421_199));
        swapper.doSwap(pkWeekend, SwapParams(true, -100e6, 4295128740));

        vm.warp(mon00 + 421_200);
        swapper.doSwap(pkWeekend, SwapParams(true, -100e6, 4295128740));

        vm.warp(mon00 + 604_800 + 3_600);
        vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.WeekendWindowClosed.selector, 3_600));
        swapper.doSwap(pkWeekend, SwapParams(true, -100e6, 4295128740));
    }

    function test_Probe_OmnibusHook_ExtremeOvershoot_ZeroBeforeSwapDelta() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP usdc = new MockERC20CP("USD Coin", "USDC", 6);
        MockERC20CP weth = new MockERC20CP("Wrapped Ether", "WETH", 18);
        MockV3AnchorCP anchor = new MockV3AnchorCP(address(weth), address(usdc), -200_311);
        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);

        (address c0, address c1) = address(weth) < address(usdc)
            ? (address(weth), address(usdc))
            : (address(usdc), address(weth));
        bool spokeIsC0 = (c0 == address(weth));
        PoolKey memory pk = PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));

        vm.startPrank(OWNER);
        hook.setHalalToken(address(usdc), true);
        hook.setHalalToken(address(weth), true);
        usdc.mint(OWNER, 100_000e6);
        weth.mint(OWNER, 50 ether);
        usdc.approve(address(hook), 100_000e6);
        weth.approve(address(hook), 50 ether);
        hook.depositOmnibus(address(usdc), 100_000e6);
        hook.depositOmnibus(address(weth), 50 ether);

        MizanOmnibusV3Hook.OmnibusV3Config memory cfg = _defaultCfg(address(anchor), spokeIsC0, false, false);
        cfg.maxSpokeAcquireRaw = 1 ether;
        cfg.overshootFeePips = 40_000;
        cfg.maxFeePips = 50_000;
        bytes32 pid = hook.registerPool(pk, cfg);

        hook.setBlackoutConfig(
            pid,
            MizanOmnibusV3Hook.BlackoutSchedule({
                enabled: true,
                enableMeanRevSkew: true,
                blackoutUndercutPips: 100,
                makerAccumFeePips: 50,
                makerShieldFeePips: 25_000,
                excursionTriggerBps: 10,
                friCloseSqrtP: anchor.sqrtPriceX96() - 10_000
            })
        );
        vm.stopPrank();

        vm.warp(345_600 + 424_800);

        HookSwapperCP swapper = new HookSwapperCP(pm);
        uint160 minLim = 4295128740;
        uint160 maxLim = 1461446703485210103287273052203988822378723970341;

        swapper.doSwap(pk, SwapParams(!spokeIsC0, -int256(uint256(type(uint128).max)), !spokeIsC0 ? minLim : maxLim));
        require(pm.lastBeforeSwapDelta() == 0, "BeforeSwapDelta != 0 on extreme exact-in");
        uint24 fee1 = pm.lastBeforeSwapFeeFlag() & 0x3fffff;
        require(fee1 <= 50_000 && (pm.lastBeforeSwapFeeFlag() & hook.OVERRIDE_FEE_FLAG()) != 0, "invalid fee flag");

        swapper.doSwap(pk, SwapParams(spokeIsC0, int256(1e24), spokeIsC0 ? minLim : maxLim));
        require(pm.lastBeforeSwapDelta() == 0, "BeforeSwapDelta != 0 on extreme exact-out");
        uint24 fee2 = pm.lastBeforeSwapFeeFlag() & 0x3fffff;
        require(fee2 <= 50_000 && (pm.lastBeforeSwapFeeFlag() & hook.OVERRIDE_FEE_FLAG()) != 0, "invalid fee flag 2");
    }

    function test_Probe_OmnibusHook_RestingAnchor_SpokeIsC0_ExactSeam() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP tokA = new MockERC20CP("Token A", "TOKA", 6);
        MockERC20CP tokB = new MockERC20CP("Token B", "TOKB", 6);
        (address c0, address c1) = address(tokA) < address(tokB)
            ? (address(tokA), address(tokB))
            : (address(tokB), address(tokA));

        MockV3AnchorCP anchor = new MockV3AnchorCP(c0, c1, 950);
        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);

        vm.startPrank(OWNER);
        hook.setHalalToken(c0, true);
        hook.setHalalToken(c1, true);
        MockERC20CP(c0).mint(OWNER, 10_000e6);
        MockERC20CP(c1).mint(OWNER, 10_000e6);
        MockERC20CP(c0).approve(address(hook), 10_000e6);
        MockERC20CP(c1).approve(address(hook), 10_000e6);
        hook.depositOmnibus(c0, 10_000e6);
        hook.depositOmnibus(c1, 10_000e6);

        PoolKey memory pk = PoolKey(c0, c1, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        bytes32 pid = hook.registerPool(pk, _defaultCfg(address(anchor), true, false, false));
        vm.stopPrank();

        (,,,,,,,,,,,,,,,,, uint128 rLiq, int24 rLo, int24 rHi,,) = hook.poolConfigs(pid);
        require(rLiq > 0 && rLo == 950 && rHi == 960, "spokeIsC0 exact fl seam [fl, cl] failed");
        require(pm.poolLiquidity(pid) == rLiq, "PM resting liquidity mismatch");
        require(hook.vaultBalance(OWNER, c0) >= (10_000e6 * 995) / 1000, "spokeIsC0 locked > 0.5%");
    }

    function test_Probe_ZeroCapExecutor_CallbackSpoofAndReentrancy() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP weth = new MockERC20CP("WETH", "WETH", 18);
        MockERC20CP uni = new MockERC20CP("UNI", "UNI", 18);
        MockFirepitCP fp = new MockFirepitCP();

        address[] memory initToks = new address[](0);
        MizanZeroCapUnlockExecutor exec = _deployExec(
            address(pm), address(weth), address(uni), address(0x10), address(0x20), address(fp), initToks
        );

        vm.prank(ALICE);
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.unlockCallback(abi.encode(uint8(1), ""));

        vm.prank(address(pm));
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.unlockCallback(abi.encode(uint8(1), ""));

        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.uniswapV3SwapCallback(100, 0, abi.encode(uint8(4), address(weth)));

        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.pancakeV3SwapCallback(100, 0, abi.encode(uint8(4), address(weth)));

        SpoofCallerPoolCP wrongCaller = new SpoofCallerPoolCP(address(weth), address(uni), exec);
        MizanZeroCapUnlockExecutor.UniSourceLeg[] memory legs = new MizanZeroCapUnlockExecutor.UniSourceLeg[](1);
        legs[0] = MizanZeroCapUnlockExecutor.UniSourceLeg({
            v3Pool: address(wrongCaller),
            zeroForOne: true,
            exactUniOut: 1e18,
            payToken: address(weth)
        });
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidCallback.selector);
        exec.executeMultiVenueUniSplit(legs);
    }

    function test_Probe_ZeroCapExecutor_ForbiddenHalalTokens_ConstructorSetAndCycle() public {
        MockPoolManagerCP pm = new MockPoolManagerCP();
        MockERC20CP weth = new MockERC20CP("WETH", "WETH", 18);
        MockERC20CP uni = new MockERC20CP("UNI", "UNI", 18);
        MockERC20CP usdc = new MockERC20CP("USDC", "USDC", 6);
        MockFirepitCP fp = new MockFirepitCP();

        address[4] memory forbidden = [BASE_AAVE, BASE_MORPHO, BASE_CBETH, BASE_WSTETH];

        for (uint256 i = 0; i < 4; i++) {
            address[] memory badInit = new address[](1);
            badInit[0] = forbidden[i];
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, forbidden[i]));
            this.deployExternal(
                "MizanZeroCapUnlockExecutor.sol:MizanZeroCapUnlockExecutor",
                abi.encode(address(pm), address(weth), address(uni), address(0x10), address(0x20), address(fp), badInit)
            );
        }

        address[] memory empty = new address[](0);
        vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, BASE_AAVE));
        this.deployExternal(
            "MizanZeroCapUnlockExecutor.sol:MizanZeroCapUnlockExecutor",
            abi.encode(address(pm), BASE_AAVE, address(uni), address(0x10), address(0x20), address(fp), empty)
        );

        MizanZeroCapUnlockExecutor exec = _deployExec(
            address(pm), address(weth), address(uni), address(0x10), address(0x20), address(fp), empty
        );
        exec.setHalalToken(address(usdc), true);

        for (uint256 i = 0; i < 4; i++) {
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, forbidden[i]));
            exec.setHalalToken(forbidden[i], true);
        }

        MizanZeroCapUnlockExecutor.V3SwapStep[] memory noSteps = new MizanZeroCapUnlockExecutor.V3SwapStep[](0);
        vm.expectRevert(MizanZeroCapUnlockExecutor.InvalidAmountSpecified.selector);
        exec.executeV4UnlockAtomicCycle(
            MizanZeroCapUnlockExecutor.V4UnlockCycleParams({
                v4Key: PoolKey(address(weth), address(usdc), 500, 10, address(0)),
                v4ZeroForOne: true,
                v4AmountSpecified: 0,
                v3Steps: noSteps,
                profitToken: address(weth),
                minProfit: 1
            })
        );

        for (uint256 i = 0; i < 4; i++) {
            vm.expectRevert(abi.encodeWithSelector(MizanZeroCapUnlockExecutor.NonHalalTokenForbidden.selector, forbidden[i]));
            exec.executeV4UnlockAtomicCycle(
                MizanZeroCapUnlockExecutor.V4UnlockCycleParams({
                    v4Key: PoolKey(address(weth), forbidden[i], 500, 10, address(0)),
                    v4ZeroForOne: true,
                    v4AmountSpecified: -1e18,
                    v3Steps: noSteps,
                    profitToken: address(weth),
                    minProfit: 1
                })
            );
        }

        MizanOmnibusV3Hook hook = _deployHook(address(pm), OWNER, KEEPER);
        address[5] memory hookForbidden = [BASE_AAVE, BASE_MORPHO, BASE_CBETH, BASE_WSTETH, BASE_VVV];
        vm.startPrank(OWNER);
        for (uint256 i = 0; i < 5; i++) {
            vm.expectRevert(abi.encodeWithSelector(MizanOmnibusV3Hook.NonHalalOrExcludedToken.selector, hookForbidden[i]));
            hook.setHalalToken(hookForbidden[i], true);
        }
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  4. DIFFERENTIAL & STRESS CHECKS (512-bit _mulDiv & MizanAlphaMath)
    // ═══════════════════════════════════════════════════════════════════════════

    function test_Differential_MulDiv_512Bit_And_AlphaMath_ReferenceVectors() public {
        require(
            fMulDivH.exposed_mulDiv(1 << 200, 1 << 200, (1 << 190) + 7)
                == 1645504557321206042154969182557350504982735865633579863341268992,
            "512-bit mulDiv odd divisor mismatch"
        );
        require(
            fMulDivH.exposed_mulDiv(type(uint256).max, type(uint256).max - 1, type(uint256).max) == type(uint256).max - 1,
            "max mulDiv"
        );
        require(fMulDivH.exposed_mulDiv(1 << 255, (1 << 255) + 3, 1 << 255) == (1 << 255) + 3, "pow2 512-bit mulDiv");

        require(fMathH.sqrt(0) == 0, "sqrt(0)");
        require(fMathH.sqrt(1) == 1, "sqrt(1)");
        require(fMathH.sqrt(3) == 1, "sqrt(3)");
        require(fMathH.sqrt(4) == 2, "sqrt(4)");
        require(fMathH.sqrt(type(uint256).max) == 340282366920938463463374607431768211455, "sqrt(MAX_UINT256)");

        require(fMathH.geometricBenchmarkIndex(2000e8, 2000e8) == 1e18, "idx 1x");
        require(fMathH.geometricBenchmarkIndex(2000e8, 4000e8) == 1414213562373095048, "idx 2x");
        require(fMathH.geometricBenchmarkIndex(2000e8, 500e8) == 500000000000000000, "idx 0.25x");

        require(fMathH.valueBaseInQuoteUnits(1e18, 2000e8, 18, 6) == 2000e6, "WETH->USDC");
        require(fMathH.valueBaseInQuoteUnits(1e8, 90000e8, 8, 6) == 90000e6, "cbBTC->USDC");
        require(fMathH.valueBaseInQuoteUnits(1e6, 2000e8, 6, 18) == 2000e18, "USDC->18dec");
        require(fMathH.valueBaseInQuoteUnits(1e18, 150000000, 18, 18) == 15e17, "18->18 at 1.5");

        require(fMathH.computeInventorySkewBps(5000, 5000) == 0, "50/50");
        require(fMathH.computeInventorySkewBps(6500, 3500) == 1500, "65/35");
        require(fMathH.computeInventorySkewBps(6501, 3499) == 1501, "65.01/34.99");
        require(fMathH.computeInventorySkewBps(3500, 6500) == 1500, "35/65");
        require(fMathH.computeInventorySkewBps(10000, 0) == 5000, "100/0");

        // Exact 1500 bps vs 1501 bps skew crystallization boundary
        MizanAlphaMath.computeAlphaHwmFeeShares(6500, 3500, 1000e12, 1e6, 1, 1e8, 1e8, 1e12, 2000);
        vm.expectRevert(abi.encodeWithSelector(MizanAlphaMath.InventorySkewExceedsCrystallizeGate.selector, 1501, 1500));
        this.callComputeAlphaFee(6501, 3499);
    }

    function callComputeAlphaFee(uint256 bVal, uint256 qVal) external pure returns (uint256, uint256) {
        return MizanAlphaMath.computeAlphaHwmFeeShares(bVal, qVal, 1000e12, 1e6, 1, 1e8, 1e8, 1e12, 2000);
    }

    function testFuzz_Differential_AlphaMath_And_MulDiv(uint256 a, uint256 b, uint256 d, uint64 p0, uint64 p1) public view {
        if (d == 0) d = 1;
        uint256 mm = mulmod(a, b, type(uint256).max);
        uint256 prod0;
        uint256 prod1;
        unchecked {
            prod0 = a * b;
            prod1 = mm - prod0 - (mm < prod0 ? 1 : 0);
        }
        if (d <= prod1) {
            if (prod1 == type(uint256).max) return;
            d = prod1 + 1;
        }
        uint256 q = fMulDivH.exposed_mulDiv(a, b, d);
        uint256 rem = mulmod(a, b, d);
        uint256 qd_mm = mulmod(q, d, type(uint256).max);
        uint256 qd_0;
        uint256 qd_1;
        unchecked {
            qd_0 = q * d;
            qd_1 = qd_mm - qd_0 - (qd_mm < qd_0 ? 1 : 0);
            uint256 sum0 = qd_0 + rem;
            uint256 sum1 = qd_1 + (sum0 < qd_0 ? 1 : 0);
            require(sum0 == prod0 && sum1 == prod1, "512-bit mulDiv reconstruction failed");
        }

        uint256 z = fMathH.sqrt(a);
        require(z * z <= a, "sqrt^2 > y");
        if (z < (1 << 128) - 1) {
            require((z + 1) * (z + 1) > a, "(sqrt+1)^2 <= y");
        }

        uint256 initPx = uint256(p0) + 1;
        uint256 curPx = uint256(p1) + 1;
        uint256 idx = fMathH.geometricBenchmarkIndex(initPx, curPx);
        require(idx > 0 || curPx * 1e36 < initPx, "zero index");
    }

    function _defaultCfg(address anchor, bool spokeIsC0, bool weekendOnly, bool comexAirGap)
        internal
        pure
        returns (MizanOmnibusV3Hook.OmnibusV3Config memory)
    {
        return MizanOmnibusV3Hook.OmnibusV3Config({
            active: true,
            v3Invert: false,
            spokeIsCurrency0: spokeIsC0,
            weekendOnly: weekendOnly,
            comexAirGapEnabled: comexAirGap,
            v3Anchor: anchor,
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
            maxSpokeAcquireRaw: 10_000e18
        });
    }
}
