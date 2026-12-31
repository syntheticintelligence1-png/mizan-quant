// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "./MizanV2Hook.sol";

/// @title MizanZeroCapUnlockExecutor v2 (100% Halal Pure-Spot, Zero-Riba, Zero-Capital Offense Engine)
/// @notice Base Mainnet (`chainId = 8453`) Engine #3 executor:
///   1. Hard-locked `hardForbiddenToken` blacklist (`BASE_AAVE`, `BASE_MORPHO`, `BASE_CBETH`, `BASE_WSTETH`)
///      plus strict `halalTokenAllowed` whitelist (`NonHalalTokenForbidden`) enforced in constructor,
///      `setHalalToken`, `executeV4UnlockAtomicCycle` (`currency0`, `currency1`, `profitToken`, and every
///      `v3Steps[i]` `inTok`/`outTok`), `executeBaseFirepitKnapsackSweep`, and `executeMultiVenueUniSplit`.
///   2. Exact `uniSpent` + `expectedUniCostWeth` + `maxUniSpent` profit-guard accounting.
///   3. Safe low-level ERC-20 `_safeTransfer` / `_safeApprove` + `uniswapV3SwapCallback` & `pancakeV3SwapCallback`
///      (covering Uniswap v3, Aerodrome Slipstream CL, and PancakeSwap v3 on Base).
///   4. Strict EIP-1153 transient callback caller authentication (`TSLOT_ACTIVE_MODE` + `TSLOT_EXPECTED_V3_POOL`).

interface IERC20 {
    function balanceOf(address a) external view returns (uint256);
}

interface IWETH9 is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

interface IUniV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

interface IV3OpenFeeAdapter {
    struct CollectParams {
        address pool;
        uint128 amount0Requested;
        uint128 amount1Requested;
    }
    function collect(CollectParams[] calldata collectParams) external;
}

interface IV4FeeAdapter {
    struct CollectParams {
        address currency;
        uint256 amount;
    }
    function collect(CollectParams[] calldata params) external;
}

interface IFirepit {
    function MAX_RELEASE_LENGTH() external view returns (uint256);
    function threshold() external view returns (uint256);
    function nonce() external view returns (uint256);
    function TOKEN_JAR() external view returns (address);
    function release(uint256 _nonce, address[] calldata assets, address recipient) external;
}

contract MizanZeroCapUnlockExecutor {
    address public immutable OWNER;
    address public immutable POOL_MANAGER;
    address public immutable WETH;
    address public immutable UNI;
    address public immutable V3_FEE_ADAPTER;
    address public immutable V4_FEE_ADAPTER;
    address public immutable FIREPIT;

    // Hard-forbidden Base Mainnet riba lending & LST tokens (cannot be whitelisted even by OWNER).
    address public constant BASE_AAVE   = 0x63706e401c06ac8513145b7687A14804d17f814b;
    address public constant BASE_MORPHO = 0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842;
    address public constant BASE_CBETH  = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address public constant BASE_WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;

    /// @notice Strict on-chain Shariah pure-spot token whitelist (excludes AAVE, MORPHO, cbETH, wstETH, etc.).
    mapping(address => bool) public halalTokenAllowed;

    /// @notice Immutable hard-forbidden riba/LST token registry.
    mapping(address => bool) public hardForbiddenToken;

    uint160 internal constant MIN_SQRT_PRICE_PLUS_1 = 4295128740;
    uint160 internal constant MAX_SQRT_PRICE_MINUS_1 =
        1461446703485210103287273052203988822378723970341;

    uint256 internal constant TSLOT_ACTIVE_MODE =
        0x77e1c4a9b2d3058f91c2e4a7b5d0f318a2c4e6b8d0f21436587a9cbe0d1f2a3b;
    uint256 internal constant TSLOT_EXPECTED_V3_POOL =
        0x77e1c4a9b2d3058f91c2e4a7b5d0f318a2c4e6b8d0f21436587a9cbe0d1f2a3c;

    error Unauthorized();
    error InvalidCallback();
    error InvalidAmountSpecified();
    error MaxReleaseLengthExceeded();
    error NonHalalTokenForbidden(address token);
    error MaxUniSpentExceeded(uint256 spent, uint256 maxAllowed);
    error ZeroCapitalProfitInsufficient(uint256 realized, uint256 required);
    error InsufficientUniSourced(uint256 have, uint256 need);
    error TransferFailed();

    event HalalTokenUpdated(address indexed token, bool allowed);
    event AtomicV4CycleExecuted(address indexed profitToken, uint256 netProfit);
    event FirepitKnapsackExecuted(uint256 indexed nonce, uint256 v3PoolsCollected, uint256 uniSpent, uint256 netProfitWeth);

    struct V3SwapStep {
        address pool;
        bool zeroForOne;
        uint256 amountIn; // 0 => use full contract balance of input token
    }

    struct V4UnlockCycleParams {
        PoolKey v4Key;
        bool v4ZeroForOne;
        int256 v4AmountSpecified;
        V3SwapStep[] v3Steps;
        address profitToken;
        uint256 minProfit;
    }

    struct UniSourceLeg {
        address v3Pool;
        bool zeroForOne;
        uint256 exactUniOut;
        address payToken;
    }

    struct FirepitKnapsackParams {
        IV3OpenFeeAdapter.CollectParams[] v3Collects;
        IV4FeeAdapter.CollectParams[] v4Collects;
        UniSourceLeg[] uniLegs;
        address[] releaseAssets;     // strictly <= 20 AND every token must pass `halalTokenAllowed`!
        V3SwapStep[] liquidations;
        uint256 maxUniSpent;         // 0 for pure $0-cap flash mode; <= 2000e18 for Full-JIT mode
        uint256 expectedUniCostWeth; // exact WETH mark-to-market cost of any pre-funded UNI spent!
        uint256 minProfitWeth;       // required net WETH profit ABOVE `expectedUniCostWeth`!
    }

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert Unauthorized();
        _;
    }

    constructor(
        address _poolManager,
        address _weth,
        address _uni,
        address _v3FeeAdapter,
        address _v4FeeAdapter,
        address _firepit,
        address[] memory _initialHalalTokens
    ) {
        OWNER = msg.sender;
        POOL_MANAGER = _poolManager;
        WETH = _weth;
        UNI = _uni;
        V3_FEE_ADAPTER = _v3FeeAdapter;
        V4_FEE_ADAPTER = _v4FeeAdapter;
        FIREPIT = _firepit;

        hardForbiddenToken[BASE_AAVE] = true;
        hardForbiddenToken[BASE_MORPHO] = true;
        hardForbiddenToken[BASE_CBETH] = true;
        hardForbiddenToken[BASE_WSTETH] = true;

        if (hardForbiddenToken[_weth]) revert NonHalalTokenForbidden(_weth);
        if (hardForbiddenToken[_uni]) revert NonHalalTokenForbidden(_uni);

        // Native ETH, WETH, UNI allowed by default + explicit initial pure-spot whitelist
        halalTokenAllowed[address(0)] = true;
        halalTokenAllowed[_weth] = true;
        halalTokenAllowed[_uni] = true;
        for (uint256 i = 0; i < _initialHalalTokens.length; i++) {
            address tok = _initialHalalTokens[i];
            if (hardForbiddenToken[tok]) revert NonHalalTokenForbidden(tok);
            halalTokenAllowed[tok] = true;
            emit HalalTokenUpdated(tok, true);
        }
    }

    receive() external payable {}

    function setHalalToken(address token, bool allowed) external onlyOwner {
        if (allowed && hardForbiddenToken[token]) revert NonHalalTokenForbidden(token);
        halalTokenAllowed[token] = allowed;
        emit HalalTokenUpdated(token, allowed);
    }

    function withdrawToken(address token, address to, uint256 amount) external onlyOwner {
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            _safeTransfer(token, to, amount);
        }
    }

    /// @notice DAY-1 #1 ENGINE: True $0-Capital Atomic Uniswap v4 `PoolManager.unlock()` + V3/PCS/AeroCL Cycle.
    function executeV4UnlockAtomicCycle(V4UnlockCycleParams calldata p)
        external
        onlyOwner
        returns (uint256 netProfit)
    {
        if (p.v4AmountSpecified == 0) revert InvalidAmountSpecified();
        _requireHalal(p.v4Key.currency0);
        _requireHalal(p.v4Key.currency1);
        _requireHalal(p.profitToken);

        for (uint256 i = 0; i < p.v3Steps.length; i++) {
            V3SwapStep calldata s = p.v3Steps[i];
            address inTok = s.zeroForOne ? IUniV3Pool(s.pool).token0() : IUniV3Pool(s.pool).token1();
            address outTok = s.zeroForOne ? IUniV3Pool(s.pool).token1() : IUniV3Pool(s.pool).token0();
            _requireHalal(inTok);
            _requireHalal(outTok);
        }

        uint256 balBefore = _balOf(p.profitToken);
        _tstore(TSLOT_ACTIVE_MODE, 1);
        IPoolManager(POOL_MANAGER).unlock(abi.encode(uint8(1), abi.encode(p)));
        _tstore(TSLOT_ACTIVE_MODE, 0);
        _tstore(TSLOT_EXPECTED_V3_POOL, 0);

        uint256 balAfter = _balOf(p.profitToken);
        uint256 realized = balAfter > balBefore ? balAfter - balBefore : 0;
        if (realized < p.minProfit) {
            revert ZeroCapitalProfitInsufficient(realized, p.minProfit);
        }
        netProfit = realized;
        emit AtomicV4CycleExecuted(p.profitToken, netProfit);
    }

    /// @notice ENGINE B: Base `OptimismBridgedResourceFirepit` Knapsack Sweep (100% Halal Whitelisted + UNI-Spent Guard).
    function executeBaseFirepitKnapsackSweep(FirepitKnapsackParams calldata p)
        external
        onlyOwner
        returns (uint256 netProfitWeth)
    {
        uint256 nAssets = p.releaseAssets.length;
        if (nAssets == 0 || nAssets > IFirepit(FIREPIT).MAX_RELEASE_LENGTH()) {
            revert MaxReleaseLengthExceeded();
        }
        // Gate-5 Mandatory Halal Whitelist Enforcement on EVERY released token & sourcing payToken!
        for (uint256 i = 0; i < nAssets; i++) {
            _requireHalal(p.releaseAssets[i]);
        }
        for (uint256 i = 0; i < p.uniLegs.length; i++) {
            _requireHalal(p.uniLegs[i].payToken);
        }

        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        uint256 uniBefore = IERC20(UNI).balanceOf(address(this));

        if (p.v3Collects.length > 0) {
            IV3OpenFeeAdapter(V3_FEE_ADAPTER).collect(p.v3Collects);
        }
        if (p.v4Collects.length > 0) {
            IV4FeeAdapter(V4_FEE_ADAPTER).collect(p.v4Collects);
        }

        _tstore(TSLOT_ACTIVE_MODE, 2);
        if (p.uniLegs.length > 0) {
            _enterUniFlashLeg(p, 0);
        } else {
            _executeFirepitCore(p);
        }
        _tstore(TSLOT_ACTIVE_MODE, 0);
        _tstore(TSLOT_EXPECTED_V3_POOL, 0);

        // Gate-1 Hybrid/Full-JIT Profit-Guard Fix: deduct spent pre-funded UNI cost before asserting netProfitWeth!
        uint256 uniAfter = IERC20(UNI).balanceOf(address(this));
        uint256 uniSpent = uniBefore > uniAfter ? uniBefore - uniAfter : 0;
        if (uniSpent > p.maxUniSpent) {
            revert MaxUniSpentExceeded(uniSpent, p.maxUniSpent);
        }

        uint256 wethAfter = IERC20(WETH).balanceOf(address(this));
        uint256 wethGain = wethAfter > wethBefore ? wethAfter - wethBefore : 0;
        uint256 requiredWeth = p.expectedUniCostWeth + p.minProfitWeth;
        if (wethGain < requiredWeth) {
            revert ZeroCapitalProfitInsufficient(wethGain, requiredWeth);
        }
        netProfitWeth = wethGain - p.expectedUniCostWeth;
        emit FirepitKnapsackExecuted(IFirepit(FIREPIT).nonce() - 1, p.v3Collects.length, uniSpent, netProfitWeth);
    }

    function executeMultiVenueUniSplit(UniSourceLeg[] calldata legs)
        external
        onlyOwner
        returns (uint256 totalUniOut)
    {
        uint256 u0 = IERC20(UNI).balanceOf(address(this));
        _tstore(TSLOT_ACTIVE_MODE, 3);
        for (uint256 i = 0; i < legs.length; i++) {
            UniSourceLeg calldata lg = legs[i];
            _requireHalal(lg.payToken);
            if (lg.exactUniOut == 0 || lg.exactUniOut > uint256(type(int256).max)) {
                revert InvalidAmountSpecified();
            }
            _tstore(TSLOT_EXPECTED_V3_POOL, uint256(uint160(lg.v3Pool)));
            IUniV3Pool(lg.v3Pool).swap(
                address(this),
                lg.zeroForOne,
                -int256(lg.exactUniOut),
                lg.zeroForOne ? MIN_SQRT_PRICE_PLUS_1 : MAX_SQRT_PRICE_MINUS_1,
                abi.encode(uint8(3), lg.payToken)
            );
            _tstore(TSLOT_EXPECTED_V3_POOL, 0);
        }
        _tstore(TSLOT_ACTIVE_MODE, 0);
        _tstore(TSLOT_EXPECTED_V3_POOL, 0);
        totalUniOut = IERC20(UNI).balanceOf(address(this)) - u0;
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != POOL_MANAGER || _tload(TSLOT_ACTIVE_MODE) != 1) revert InvalidCallback();
        (uint8 mode, bytes memory inner) = abi.decode(data, (uint8, bytes));
        if (mode != 1) revert InvalidCallback();

        V4UnlockCycleParams memory p = abi.decode(inner, (V4UnlockCycleParams));

        int256 delta = IPoolManager(POOL_MANAGER).swap(
            p.v4Key,
            SwapParams({
                zeroForOne: p.v4ZeroForOne,
                amountSpecified: p.v4AmountSpecified,
                sqrtPriceLimitX96: p.v4ZeroForOne ? MIN_SQRT_PRICE_PLUS_1 : MAX_SQRT_PRICE_MINUS_1
            }),
            ""
        );

        int128 d0 = int128(delta >> 128);
        int128 d1 = int128(delta);

        if (d0 > 0) {
            IPoolManager(POOL_MANAGER).take(p.v4Key.currency0, address(this), uint256(uint128(d0)));
            if (p.v4Key.currency0 == address(0)) {
                IWETH9(WETH).deposit{value: uint256(uint128(d0))}();
            }
        }
        if (d1 > 0) {
            IPoolManager(POOL_MANAGER).take(p.v4Key.currency1, address(this), uint256(uint128(d1)));
            if (p.v4Key.currency1 == address(0)) {
                IWETH9(WETH).deposit{value: uint256(uint128(d1))}();
            }
        }

        _runV3Steps(p.v3Steps);

        if (d0 < 0) _settleV4(p.v4Key.currency0, uint256(uint128(-d0)));
        if (d1 < 0) _settleV4(p.v4Key.currency1, uint256(uint128(-d1)));

        _tstore(TSLOT_EXPECTED_V3_POOL, 0);
        _tstore(TSLOT_ACTIVE_MODE, 0);
        return "";
    }

    /// @notice Authenticated Uniswap v3 & Aerodrome Slipstream CL swap callback.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        _handleV3Callback(amount0Delta, amount1Delta, data);
    }

    /// @notice Authenticated PancakeSwap v3 swap callback (unlocks Base PCS PAXG/USDC & long-tail pools!).
    function pancakeV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        _handleV3Callback(amount0Delta, amount1Delta, data);
    }

    function _handleV3Callback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) internal {
        if (_tload(TSLOT_ACTIVE_MODE) == 0) revert InvalidCallback();
        if (msg.sender != address(uint160(_tload(TSLOT_EXPECTED_V3_POOL)))) revert InvalidCallback();

        uint8 tag = abi.decode(data, (uint8));
        uint256 owe = amount0Delta > 0 ? uint256(amount0Delta) : uint256(amount1Delta);

        if (tag == 2) {
            (, FirepitKnapsackParams memory p, uint256 legIdx) =
                abi.decode(data, (uint8, FirepitKnapsackParams, uint256));
            address payTok = p.uniLegs[legIdx].payToken;
            address callerPool = msg.sender;
            if (legIdx + 1 < p.uniLegs.length) {
                _enterUniFlashLeg(p, legIdx + 1);
            } else {
                _executeFirepitCore(p);
            }
            _safeTransfer(payTok, callerPool, owe);
        } else if (tag == 3 || tag == 4) {
            (, address payTok) = abi.decode(data, (uint8, address));
            _safeTransfer(payTok, msg.sender, owe);
        } else {
            revert InvalidCallback();
        }
    }

    function _enterUniFlashLeg(FirepitKnapsackParams memory p, uint256 legIdx) internal {
        UniSourceLeg memory lg = p.uniLegs[legIdx];
        if (lg.exactUniOut == 0 || lg.exactUniOut > uint256(type(int256).max)) {
            revert InvalidAmountSpecified();
        }
        _tstore(TSLOT_EXPECTED_V3_POOL, uint256(uint160(lg.v3Pool)));
        IUniV3Pool(lg.v3Pool).swap(
            address(this),
            lg.zeroForOne,
            -int256(lg.exactUniOut),
            lg.zeroForOne ? MIN_SQRT_PRICE_PLUS_1 : MAX_SQRT_PRICE_MINUS_1,
            abi.encode(uint8(2), p, legIdx)
        );
        _tstore(TSLOT_EXPECTED_V3_POOL, 0);
    }

    function _executeFirepitCore(FirepitKnapsackParams memory p) internal {
        uint256 reqUni = IFirepit(FIREPIT).threshold();
        uint256 haveUni = IERC20(UNI).balanceOf(address(this));
        if (haveUni < reqUni) revert InsufficientUniSourced(haveUni, reqUni);

        _safeApprove(UNI, FIREPIT, reqUni);
        IFirepit(FIREPIT).release(IFirepit(FIREPIT).nonce(), p.releaseAssets, address(this));

        uint256 nativeBal = address(this).balance;
        if (nativeBal > 0) {
            IWETH9(WETH).deposit{value: nativeBal}();
        }

        _runV3Steps(p.liquidations);
    }

    function _runV3Steps(V3SwapStep[] memory steps) internal {
        for (uint256 i = 0; i < steps.length; i++) {
            V3SwapStep memory s = steps[i];
            address inTok = s.zeroForOne ? IUniV3Pool(s.pool).token0() : IUniV3Pool(s.pool).token1();
            address outTok = s.zeroForOne ? IUniV3Pool(s.pool).token1() : IUniV3Pool(s.pool).token0();
            _requireHalal(inTok);
            _requireHalal(outTok);
            uint256 amt = s.amountIn == 0 ? IERC20(inTok).balanceOf(address(this)) : s.amountIn;
            if (amt == 0) continue;
            if (amt > uint256(type(int256).max)) revert InvalidAmountSpecified();
            _tstore(TSLOT_EXPECTED_V3_POOL, uint256(uint160(s.pool)));
            IUniV3Pool(s.pool).swap(
                address(this),
                s.zeroForOne,
                int256(amt),
                s.zeroForOne ? MIN_SQRT_PRICE_PLUS_1 : MAX_SQRT_PRICE_MINUS_1,
                abi.encode(uint8(4), inTok)
            );
            _tstore(TSLOT_EXPECTED_V3_POOL, 0);
        }
    }

    function _requireHalal(address tok) internal view {
        if (!halalTokenAllowed[tok] || hardForbiddenToken[tok]) {
            revert NonHalalTokenForbidden(tok);
        }
    }

    function _settleV4(address currency, uint256 amount) internal {
        if (currency == address(0)) {
            if (address(this).balance < amount) {
                IWETH9(WETH).withdraw(amount - address(this).balance);
            }
            IPoolManager(POOL_MANAGER).settle{value: amount}();
        } else {
            IPoolManager(POOL_MANAGER).sync(currency);
            _safeTransfer(currency, POOL_MANAGER, amount);
            IPoolManager(POOL_MANAGER).settle();
        }
    }

    function _safeTransfer(address token, address to, uint256 value) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, value));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _safeApprove(address token, address spender, uint256 value) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, value));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) {
            (bool ok0, bytes memory ret0) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, 0));
            if (!ok0 || (ret0.length != 0 && !abi.decode(ret0, (bool)))) revert TransferFailed();
            (ok, ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, value));
            if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
        }
    }

    function _balOf(address tok) internal view returns (uint256) {
        return tok == address(0) ? address(this).balance : IERC20(tok).balanceOf(address(this));
    }

    function _tstore(uint256 slot, uint256 v) internal {
        assembly {
            tstore(slot, v)
        }
    }

    function _tload(uint256 slot) internal view returns (uint256 v) {
        assembly {
            v := tload(slot)
        }
    }
}
