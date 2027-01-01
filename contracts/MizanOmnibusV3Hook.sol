// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "./MizanV2Hook.sol";
import {ModifyLiquidityParams} from "./MizanDynamicFeeHook.sol";

interface IPoolManagerV3H {
    function unlock(bytes calldata data) external returns (bytes memory);
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
    function mint(address to, uint256 id, uint256 amount) external;
    function burn(address from, uint256 id, uint256 amount) external;
    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function extsload(bytes32 slot) external view returns (bytes32);
}

interface IV3AnchorDual {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// @title MizanOmnibusV3Hook (Base Mainnet Singularity v3.3 — Multi-Tenant Vault-Isolated Omnibus Hook)
/// @notice Production Uniswap v4 Dynamic-Fee Omnibus Hook for Base Mainnet (`chainId = 8453`):
///   - ZERO `BeforeSwapDelta`, `OVERRIDE_FEE_FLAG = 0x400000`, `0.00%` MIZAN protocol fee.
///   - ZERO `GASPRICE`, `BASEFEE`, `ORIGIN`, `COINBASE` opcodes in runtime bytecode.
///   - `$0/day`-keeper self-teleporting `slot0` inside `beforeSwap()`.
///   - `Spot ⋈ 36s-TWAP` flash-manipulation guard + post-swap anti-drag guard.
///   - Symmetric exact-in (`< 0`) and exact-out (`> 0`) `sizeConvexKPips` + piecewise overshoot defense.
///   - Exact `spokeIsCurrency0 == true` (`EURC/USDC`) `_computeRestingAnchor()` Case A `[fl, cl]` boundary fix.
///   - DST-safe UTC Weekend TradFi Air-Gap (`Fri 21:00 -> Sun 21:45 UTC`, Air-Gap `Sun 21:45 -> Mon 01:00 UTC`)
///     with unconditional `fRep = max(candidateFee, lvrFloorPips)` composition.
///   - Hardened Base Halal/Meadow token whitelist (hard-reverting `AAVE`, `MORPHO`, `VVV`, `cbETH`, `wstETH`, non-whitelisted).
///   - Multi-tenant per-LP isolated `vaultBalance[lpOwner][currency]` accounting, lazy zero-balance anchor planting,
///     and non-custodial vault exits (`withdrawOmnibus`, `withdrawAllVaultLiquidity`, `getVaultRestingAmounts`).
contract MizanOmnibusV3Hook {
    // ── Uniswap v4 Hook Permission Flags (0x3FFF == 0x28C0) ──
    uint160 public constant REQUIRED_HOOK_FLAGS = 0x28C0;
    uint160 public constant ALL_HOOK_MASK = 0x3FFF;
    uint24 public constant DYNAMIC_FEE_FLAG = 0x800000;
    uint24 public constant OVERRIDE_FEE_FLAG = 0x400000;

    uint256 internal constant PIP_DENOM = 1_000_000;
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant WEEK_SEC = 604_800;
    uint256 internal constant MONDAY_OFFSET = 259_200; // 1970-01-01 was Thursday -> +3 days aligns Monday 00:00 UTC == 0

    // DST-Safe UTC Weekend TradFi Blackout & COMEX/FX Reopening Air-Gap Constants
    uint256 public constant WEEKEND_OPEN_SEC = 421_200;       // Fri 21:00 UTC
    uint256 public constant COMEX_AIRGAP_START_SEC = 596_700; // Sun 21:45 UTC (protects both EDT 22:00 & EST 23:00!)
    uint256 public constant COMEX_AIRGAP_END_SEC = 3_600;     // Mon 01:00 UTC

    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6));
    bytes32 internal constant ANCHOR_SALT = bytes32(uint256(1));
    bytes32 internal constant JIT_SALT = bytes32(uint256(2));

    // EIP-1153 Transient Storage slots (compact 2-byte domain-separated IDs to avoid 32-byte PUSH32 bloat)
    uint256 internal constant TSLOT_INTERNAL_UNLOCK = 0x7101;
    uint256 internal constant TSLOT_JIT_STATE       = 0x7102;
    uint256 internal constant TSLOT_ANCHOR_SP       = 0x7103;
    uint256 internal constant FLOW0 = 0x710b;
    uint256 internal constant FLOW1 = 0x710c;
    uint256 internal constant TSLOT_ULK_META        = 0x7105;
    uint256 internal constant TSLOT_ULK_LP_OWNER    = 0x7106;
    uint256 internal constant TSLOT_ULK_PID         = 0x7107;
    uint256 internal constant TSLOT_ULK_CURRENCY    = 0x7108;
    uint256 internal constant TSLOT_ULK_AMOUNT      = 0x7109;
    uint256 internal constant TSLOT_ULK_RECIPIENT   = 0x710a;

    uint8 internal constant ACT_DEPOSIT_6909  = 1;
    uint8 internal constant ACT_WITHDRAW_6909 = 2;
    uint8 internal constant ACT_SEED_ANCHOR   = 3;
    uint8 internal constant ACT_WITHDRAW_ALL  = 4;

    // ── Base Mainnet (chainId = 8453) Approved Pure-Spot Halal Tokens ──
    address internal constant BASE_WETH  = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC  = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_EURC  = 0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42;
    address internal constant BASE_PAXG  = 0xe904AEA5E1b110c9174728fA2efFc8aeD19E98Ef;
    address internal constant BASE_TAO   = 0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67;
    address internal constant BASE_AERO  = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address internal constant BASE_UNI   = 0xc3De830EA07524a0761646a6a4e4be0e114a3C83;
    address internal constant BASE_NOICE = 0x9Cb41FD9dC6891BAe8187029461bfAADF6CC0C69;
    address internal constant BASE_CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;

    // ── Base Mainnet Hard-Forbidden Riba / LST / Excluded Tokens ──
    address internal constant BASE_AAVE   = 0x63706e401c06ac8513145b7687A14804d17f814b;
    address internal constant BASE_MORPHO = 0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842;
    address internal constant BASE_CBETH  = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant BASE_WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address internal constant BASE_VVV    = 0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf;

    struct OmnibusV3Config {
        bool active;
        bool v3Invert;
        bool spokeIsCurrency0;     // true if spoke asset is currency0, false if hub is currency0
        bool weekendOnly;          // true for weekend-only PAXG/USDC or EURC/USDC blackout pools
        bool comexAirGapEnabled;   // true -> hard circuit-breaker Sun 21:45 UTC .. Mon 01:00 UTC (DST-safe)
        address v3Anchor;          // Canonical live V3 / Slipstream anchor pool (mandatory)
        address lpVault;           // address(0) = solo OWNER pool; non-zero = dedicated single-LP vault
        uint32 twapWindowSec;      // e.g. 36s (intra-block flash-manipulation immune)
        int24 halfWidthTicks;      // e.g. 20 ticks (+/-20 bps ultra-concentrated Split-Book JIT wall)
        uint24 acqFeePips;         // Base acquisition fee (hub -> spoke)
        uint24 recycleFeePips;     // Express recycling fee (spoke -> hub)
        uint24 sizeConvexKPips;    // Quadratic adverse-selection shield at 100% cap (BOTH exact-in & exact-out)
        uint24 overshootFeePips;   // Piecewise overshoot fee beyond spoke cap (BOTH exact-in & exact-out)
        uint24 maxFeePips;         // Hard aggregator-safe cap <= 50_000 (5.00%)
        uint16 haircutBps;         // e.g. 9900 (99.0%)
        uint16 maxAnchorDivBps;    // Flash-manipulation breaker: |spot - twap| <= maxAnchorDivBps
        uint16 maxPostDriftBps;    // Post-swap anti-drag guard vs anchor
        uint128 restingLiq;        // Real resting concentrated liquidity ACTIVE in StateView.getLiquidity(pid)
        int24 restingLo;
        int24 restingHi;
        uint256 restingHubSeedRaw; // Raw Hub wei allocated to resting StateView visibility anchor
        uint256 maxSpokeAcquireRaw; // Per-spoke acquisition cap (in spoke token raw wei)
    }

    struct BlackoutSchedule {
        bool enabled;
        bool enableMeanRevSkew;
        uint24 blackoutUndercutPips; // e.g. 380 (3.80 bp)
        uint24 makerAccumFeePips;    // e.g. 50 (0.50 bp)
        uint24 makerShieldFeePips;   // e.g. 6_000 (60.00 bp)
        uint16 excursionTriggerBps;  // e.g. 20 bp
        uint160 friCloseSqrtP;       // Friday close sqrtPriceX96 in pool orientation
    }

    struct PoolMeta {
        address currency0;
        address currency1;
        int24 tickSpacing;
    }

    address public immutable POOL_MANAGER;
    address public immutable OWNER;
    address public keeper;
    address public cloneFactory;
    bool public paused;

    mapping(bytes32 => OmnibusV3Config) public poolConfigs;
    mapping(bytes32 => PoolMeta) internal poolMetas;
    mapping(bytes32 => uint160) public oracleSqrtPriceX96;
    mapping(bytes32 => BlackoutSchedule) internal blackoutConfigs;

    // Hardened Halal Whitelist & Multi-Tenant Vault Isolation
    mapping(address => bool) public halalTokenAllowed;
    mapping(address => bool) public hardForbiddenToken;
    mapping(address => bool) public authorizedVaults;
    mapping(address => bytes32) public vaultPoolId;
    mapping(address => mapping(address => uint256)) public vaultBalance;

    error Unauthorized();
    error Paused();
    error PoolInactive();
    error InvalidConfig();
    error TransferFailed();
    error InsufficientOmnibusSide();
    error AnchorUnavailable();
    error AnchorDivergenceExceeded(uint160 spotSp, uint160 twapSp);
    error Slot0AnchorDriftExceeded(uint160 postSp, uint160 anchorSp);
    error ComexReopenAirGapActive(uint256 secOfWeek);
    error WeekendWindowClosed(uint256 secOfWeek);
    error NonHalalOrExcludedToken(address token);

    event HalalTokenUpdated(address indexed token, bool allowed);
    event CloneFactoryUpdated(address indexed cloneFactory);
    event VaultAuthorized(address indexed vault, bool allowed);
    event PoolRegistered(bytes32 indexed poolId, address indexed lpOwner, address c0, address c1, address v3Anchor);
    event OmnibusDeposited(address indexed lpOwner, address indexed currency, uint256 amount);
    event OmnibusWithdrawn(address indexed lpOwner, address indexed currency, uint256 amount, address recipient);

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert Unauthorized();
        _;
    }

    modifier onlyPoolManager() {
        if (msg.sender != POOL_MANAGER) revert Unauthorized();
        _;
    }

    constructor(address _poolManager, address _owner, address _keeper) {
        // Keep the three-address Singularity constructor. Each instance
        // owns its immutable stateless solver, with no registry or upgrade path.
        arc = new ArcWall();
        if (_poolManager == address(0) || _owner == address(0) || _keeper == address(0) || _owner == _keeper) {
            revert InvalidConfig();
        }
        POOL_MANAGER = _poolManager;
        OWNER = _owner;
        keeper = _keeper;

        // Pre-populate immutable hard-forbidden tokens (riba lending, LSTs, excluded)
        hardForbiddenToken[BASE_AAVE] = true;
        hardForbiddenToken[BASE_MORPHO] = true;
        hardForbiddenToken[BASE_CBETH] = true;
        hardForbiddenToken[BASE_WSTETH] = true;
        hardForbiddenToken[BASE_VVV] = true;

        // Pre-populate verified Base Mainnet Pure-Spot Halal tokens
        halalTokenAllowed[address(0)] = true;
        halalTokenAllowed[BASE_WETH] = true;
        halalTokenAllowed[BASE_USDC] = true;
        halalTokenAllowed[BASE_EURC] = true;
        halalTokenAllowed[BASE_PAXG] = true;
        halalTokenAllowed[BASE_TAO] = true;
        halalTokenAllowed[BASE_AERO] = true;
        halalTokenAllowed[BASE_UNI] = true;
        halalTokenAllowed[BASE_NOICE] = true;
        halalTokenAllowed[BASE_CBBTC] = true;
    }

    receive() external payable {}

    // ═══════════════════════════════════════════════════════════════════════════
    //  VIEWS & HELPERS
    // ═══════════════════════════════════════════════════════════════════════════

    function computePoolId(PoolKey memory key) public pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    function omnibusBalance(address currency) public view returns (uint256) {
        return IPoolManagerV3H(POOL_MANAGER).balanceOf(address(this), uint256(uint160(currency)));
    }

    function currentSecOfWeek() public view returns (uint256) {
        return (block.timestamp + MONDAY_OFFSET) % WEEK_SEC;
    }

    function readPoolSlot0(bytes32 poolId) public view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,) = _mip001Slot0(poolId);
    }

    function _mip001Slot0(bytes32 poolId) internal view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocol) {
        bytes32 stateSlot = keccak256(abi.encodePacked(poolId, POOLS_SLOT));
        bytes32 word = IPoolManagerV3H(POOL_MANAGER).extsload(stateSlot);
        assembly ("memory-safe") {
            sqrtPriceX96 := and(word, 0xffffffffffffffffffffffffffffffffffffffff)
            tick := signextend(2, and(shr(160, word), 0xffffff))
            protocol := and(shr(184, word), 0xffffff)
        }
    }

    function _loadPoolKey(bytes32 pid) internal view returns (PoolKey memory) {
        PoolMeta storage m = poolMetas[pid];
        return PoolKey({
            currency0: m.currency0,
            currency1: m.currency1,
            fee: DYNAMIC_FEE_FLAG,
            tickSpacing: m.tickSpacing,
            hooks: address(this)
        });
    }

    function getVaultRestingAmounts(bytes32 pid)
        public
        view
        returns (address c0, uint256 amt0, address c1, uint256 amt1)
    {
        PoolMeta storage m = poolMetas[pid];
        c0 = m.currency0;
        c1 = m.currency1;
        OmnibusV3Config storage cfg = poolConfigs[pid];
        uint128 liq = cfg.restingLiq;
        if (liq == 0) return (c0, 0, c1, 0);

        (uint160 curSp, ) = readPoolSlot0(pid);
        if (curSp == 0) return (c0, 0, c1, 0);

        uint160 sa = _getSqrtRatioAtTick(cfg.restingLo);
        uint160 sb = _getSqrtRatioAtTick(cfg.restingHi);
        if (curSp <= sa) {
            amt0 = _getAmount0ForLiquidity(sa, sb, liq);
        } else if (curSp < sb) {
            amt0 = _getAmount0ForLiquidity(curSp, sb, liq);
            amt1 = _getAmount1ForLiquidity(sa, curSp, liq);
        } else {
            amt1 = _getAmount1ForLiquidity(sa, sb, liq);
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  GOVERNANCE, HALAL COMPLIANCE & MULTI-TENANT VAULT AUTHORIZATION
    // ═══════════════════════════════════════════════════════════════════════════

    function setKeeper(address _newKeeper) external onlyOwner {
        if (_newKeeper == address(0) || _newKeeper == OWNER) revert InvalidConfig();
        keeper = _newKeeper;
    }

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
    }

    function setPoolActive(bytes32 pid, bool _active) external onlyOwner {
        if (poolConfigs[pid].v3Anchor == address(0)) revert InvalidConfig();
        poolConfigs[pid].active = _active;
    }

    function setOptionalOracle(bytes32 pid, uint160 fairSp) external {
        if (msg.sender != OWNER && msg.sender != keeper) revert Unauthorized();
        oracleSqrtPriceX96[pid] = fairSp;
    }

    function setHalalToken(address token, bool allowed) external onlyOwner {
        if (allowed && hardForbiddenToken[token]) revert NonHalalOrExcludedToken(token);
        halalTokenAllowed[token] = allowed;
        emit HalalTokenUpdated(token, allowed);
    }

    function setCloneFactory(address _cloneFactory) external onlyOwner {
        if (_cloneFactory == address(0)) revert InvalidConfig();
        cloneFactory = _cloneFactory;
        emit CloneFactoryUpdated(_cloneFactory);
    }

    function authorizeVault(address vault, bool allowed) external {
        if (msg.sender != OWNER && msg.sender != cloneFactory) revert Unauthorized();
        if (vault == address(0)) revert InvalidConfig();
        authorizedVaults[vault] = allowed;
        emit VaultAuthorized(vault, allowed);
    }

    function setBlackoutConfig(bytes32 pid, BlackoutSchedule calldata bCfg) external onlyOwner {
        if (poolConfigs[pid].v3Anchor == address(0)) revert InvalidConfig();
        blackoutConfigs[pid] = bCfg;
    }

    function setFridayCloseSqrtP(bytes32 pid, uint160 friSp) external {
        if (msg.sender != OWNER && msg.sender != keeper) revert Unauthorized();
        blackoutConfigs[pid].friCloseSqrtP = friSp;
    }

    function _requireHalalToken(address token) internal view {
        if (hardForbiddenToken[token] || !halalTokenAllowed[token]) {
            revert NonHalalOrExcludedToken(token);
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  NON-CUSTODIAL PER-TENANT DEPOSIT, WITHDRAWAL & LAZY ANCHOR PLANTING
    // ═══════════════════════════════════════════════════════════════════════════

    function depositOmnibus(address currency, uint256 amount) external payable {
        if (msg.sender != OWNER && !authorizedVaults[msg.sender]) revert Unauthorized();
        _requireHalalToken(currency);
        if (currency != address(0) && msg.value != 0) revert InvalidConfig();

        uint256 amt = currency == address(0) ? msg.value : amount;
        if (amt == 0) revert InvalidConfig();
        // The single-use command binds this exact payer, asset and amount.

        address lpOwner = msg.sender;
        _unlockAction(ACT_DEPOSIT_6909, lpOwner, bytes32(0), currency, amt, address(0), 0, 0, 0);
        emit OmnibusDeposited(lpOwner, currency, amt);

        // Lazy Anchor Planting for newly launched dedicated vaults
        bytes32 vPid = vaultPoolId[lpOwner];
        if (lpOwner != OWNER && vPid != bytes32(0)) {
            OmnibusV3Config storage vCfg = poolConfigs[vPid];
            if (vCfg.active && vCfg.restingLiq == 0) {
                (uint160 curSp, int24 curTick) = readPoolSlot0(vPid);
                if (curSp > 0) {
                    PoolKey memory vKey = _loadPoolKey(vPid);
                    _seedRestingAnchorIfPositive(vPid, vKey.currency0, vKey.currency1, vKey.tickSpacing, vCfg, curTick, curSp, lpOwner, false);
                }
            }
        }
    }

    function withdrawOmnibus(address currency, uint256 amount, address payable recipient) external {
        if (msg.sender != OWNER && !authorizedVaults[msg.sender]) revert Unauthorized();
        if (amount == 0 || recipient == address(0)) revert InvalidConfig();

        address lpOwner = msg.sender;
        uint256 freeBal = vaultBalance[lpOwner][currency];
        bytes32 vPid = bytes32(0);
        int24 rLo = 0;
        int24 rHi = 0;
        uint128 burnLiq = 0;

        if (amount > freeBal) {
            vPid = vaultPoolId[lpOwner];
            if (lpOwner == OWNER || vPid == bytes32(0)) revert InsufficientOmnibusSide();

            OmnibusV3Config storage cfg = poolConfigs[vPid];
            PoolMeta storage m = poolMetas[vPid];
            if (cfg.restingLiq == 0 || (currency != m.currency0 && currency != m.currency1)) {
                revert InsufficientOmnibusSide();
            }

            (, uint256 rest0, , uint256 rest1) = getVaultRestingAmounts(vPid);
            uint256 restForCur = (currency == m.currency0) ? rest0 : rest1;
            uint256 shortfall = amount - freeBal;
            if (shortfall > restForCur || restForCur == 0) revert InsufficientOmnibusSide();

            if (shortfall >= restForCur) {
                burnLiq = cfg.restingLiq;
            } else {
                uint256 rawBurn = _mulDivUp(uint256(cfg.restingLiq), shortfall + 1, restForCur);
                burnLiq = rawBurn >= uint256(cfg.restingLiq) ? cfg.restingLiq : uint128(rawBurn);
            }

            cfg.restingLiq -= burnLiq;
            rLo = cfg.restingLo;
            rHi = cfg.restingHi;
        }

        _unlockAction(ACT_WITHDRAW_6909, lpOwner, vPid, currency, amount, address(recipient), rLo, rHi, burnLiq);
        emit OmnibusWithdrawn(lpOwner, currency, amount, recipient);
    }

    function withdrawAllVaultLiquidity(bytes32 pid, address payable recipient)
        external
        returns (uint256 amt0, uint256 amt1)
    {
        OmnibusV3Config storage cfg = poolConfigs[pid];
        if (cfg.v3Anchor == address(0)) revert InvalidConfig();
        address lpOwner = cfg.lpVault == address(0) ? OWNER : cfg.lpVault;
        if (msg.sender != lpOwner) revert Unauthorized();
        if (lpOwner != OWNER && !authorizedVaults[lpOwner]) revert Unauthorized();
        if (recipient == address(0)) revert InvalidConfig();

        PoolMeta storage m = poolMetas[pid];
        uint128 rLiq = cfg.restingLiq;
        int24 rLo = cfg.restingLo;
        int24 rHi = cfg.restingHi;
        if (rLiq > 0) {
            cfg.restingLiq = 0;
        }

        _unlockAction(ACT_WITHDRAW_ALL, lpOwner, pid, address(0), 0, address(recipient), rLo, rHi, rLiq);
        assembly ("memory-safe") {
            amt0 := tload(TSLOT_ULK_CURRENCY)
            amt1 := tload(TSLOT_ULK_AMOUNT)
        }
        if (amt0 > 0) emit OmnibusWithdrawn(lpOwner, m.currency0, amt0, recipient);
        if (amt1 > 0) emit OmnibusWithdrawn(lpOwner, m.currency1, amt1, recipient);
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  POOL REGISTRATION (SOLO OWNER + ZERO-BALANCE LAZY VAULT CLONE)
    // ═══════════════════════════════════════════════════════════════════════════

    function registerPool(PoolKey calldata key, OmnibusV3Config calldata cfgIn) external onlyOwner returns (bytes32 pid) {
        if (cfgIn.lpVault != address(0)) revert InvalidConfig();
        pid = _registerPoolInternal(key, cfgIn, OWNER);
    }

    function registerPoolForVault(PoolKey calldata key, OmnibusV3Config calldata cfgIn, address vault)
        external
        returns (bytes32 pid)
    {
        if (msg.sender != OWNER && msg.sender != cloneFactory) revert Unauthorized();
        if (vault == address(0) || !authorizedVaults[vault]) revert Unauthorized();
        if (vaultPoolId[vault] != bytes32(0)) revert InvalidConfig();

        pid = _registerPoolInternal(key, cfgIn, vault);
        vaultPoolId[vault] = pid;
    }

    function _registerPoolInternal(
        PoolKey memory key,
        OmnibusV3Config memory cfg,
        address lpOwner
    ) internal returns (bytes32 pid) {
        _requireHalalToken(key.currency0);
        _requireHalalToken(key.currency1);

        if (
            key.hooks != address(this) || key.fee != DYNAMIC_FEE_FLAG || cfg.v3Anchor == address(0)
                || cfg.halfWidthTicks <= 0 || cfg.maxFeePips > 50_000
                || cfg.haircutBps == 0 || cfg.haircutBps > 9990
        ) revert InvalidConfig();

        uint160 rawSp = _readV3SpotSqrtP(cfg.v3Anchor, cfg.v3Invert);
        if (rawSp == 0) revert AnchorUnavailable();

        int24 rawTick = _getTickAtSqrtRatio(rawSp);
        int24 seamTick = _floorTick(rawTick, key.tickSpacing);
        uint160 initSp = _getSqrtRatioAtTick(seamTick);

        pid = computePoolId(key);
        if (poolConfigs[pid].active) revert InvalidConfig();

        int24 initTick = IPoolManagerV3H(POOL_MANAGER).initialize(key, initSp);
        poolMetas[pid] = PoolMeta(key.currency0, key.currency1, key.tickSpacing);

        bool isSolo = (lpOwner == OWNER);
        cfg.active = true;
        cfg.lpVault = isSolo ? address(0) : lpOwner;
        cfg.restingLo = 0;
        cfg.restingHi = 0;
        cfg.restingLiq = 0;
        poolConfigs[pid] = cfg;

        _seedRestingAnchorIfPositive(pid, key.currency0, key.currency1, key.tickSpacing, poolConfigs[pid], initTick, initSp, lpOwner, isSolo);

        emit PoolRegistered(pid, lpOwner, key.currency0, key.currency1, cfg.v3Anchor);
    }

    function _seedRestingAnchorIfPositive(
        bytes32 pid,
        address currency0,
        address currency1,
        int24 tickSpacing,
        OmnibusV3Config storage cfg,
        int24 curTick,
        uint160 curSp,
        address lpOwner,
        bool requireInitialLiq
    ) internal {
        (int24 rLo, int24 rHi, uint128 rLiq) = _computeRestingAnchor(
            currency0, currency1, tickSpacing, cfg.spokeIsCurrency0, cfg.halfWidthTicks, cfg.restingHubSeedRaw, curTick, curSp, lpOwner
        );
        if (requireInitialLiq && rLiq == 0) revert InsufficientOmnibusSide();
        if (rLiq > 0) {
            cfg.restingLo = rLo;
            cfg.restingHi = rHi;
            cfg.restingLiq = rLiq;
            _unlockAction(ACT_SEED_ANCHOR, lpOwner, pid, address(0), 0, address(0), rLo, rHi, rLiq);
        }
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  UNISWAP v4 HOOK CALLBACKS
    // ═══════════════════════════════════════════════════════════════════════════

    function beforeInitialize(address sender, PoolKey calldata, uint160) external view onlyPoolManager returns (bytes4) {
        if (sender != address(this) && sender != OWNER) revert Unauthorized();
        return this.beforeInitialize.selector;
    }

    function beforeAddLiquidity(address sender, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != address(this)) revert Unauthorized();
        return this.beforeAddLiquidity.selector;
    }

    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int256, uint24)
    {
        if (sender == address(this)) {
            return (this.beforeSwap.selector, 0, uint24(1) | OVERRIDE_FEE_FLAG);
        }
        if (paused) revert Paused();

        bytes32 pid = computePoolId(key);
        OmnibusV3Config storage cfg = poolConfigs[pid];
        if (!cfg.active) revert PoolInactive();

        // ── 0. DST-SAFE UTC-CLOCK WEEKEND WINDOW & COMEX REOPENING AIR-GAP ──
        if (cfg.comexAirGapEnabled || cfg.weekendOnly) {
            uint256 sow = currentSecOfWeek();
            if (cfg.comexAirGapEnabled && (sow >= COMEX_AIRGAP_START_SEC || sow < COMEX_AIRGAP_END_SEC)) {
                revert ComexReopenAirGapActive(sow);
            }
            if (cfg.weekendOnly && (sow < WEEKEND_OPEN_SEC || sow >= COMEX_AIRGAP_START_SEC)) {
                revert WeekendWindowClosed(sow);
            }
        }

        // ── 1. FLASH-MANIPULATION-IMMUNE DUAL-ANCHOR BOUNDING (Spot ⋈ 36s-TWAP) ──
        address anchor = cfg.v3Anchor;
        bool inv = cfg.v3Invert;
        uint160 spotSp = _readV3SpotSqrtP(anchor, inv);
        if (spotSp == 0) revert AnchorUnavailable();

        uint32 twapWin = cfg.twapWindowSec;
        uint160 twapSp = twapWin > 0 ? _readV3TwapSqrtP(anchor, inv, twapWin) : spotSp;
        if (twapSp == 0) revert AnchorUnavailable();

        if (_driftBps(spotSp, twapSp) > uint256(cfg.maxAnchorDivBps)) {
            revert AnchorDivergenceExceeded(spotSp, twapSp);
        }

        uint160 refSp = spotSp;
        if (params.zeroForOne) {
            if (twapSp < refSp) refSp = twapSp;
        } else {
            if (twapSp > refSp) refSp = twapSp;
        }
        uint160 oraSp = oracleSqrtPriceX96[pid];
        if (oraSp > 0) {
            if (params.zeroForOne && oraSp < refSp) refSp = oraSp;
            if (!params.zeroForOne && oraSp > refSp) refSp = oraSp;
        }

        address lpOwner = cfg.lpVault == address(0) ? OWNER : cfg.lpVault;

        // ── 2. BURN RESTING ANCHOR (IF > 0) -> UNCONDITIONAL SELF-TELEPORT ──
        int24 refTick = _getTickAtSqrtRatio(refSp);
        int24 seamTick = params.zeroForOne
            ? _floorTick(refTick, key.tickSpacing)
            : _ceilTick(refTick, key.tickSpacing);
        uint160 targetSp = _getSqrtRatioAtTick(seamTick);

        (uint160 curSp, int24 curTick, uint24 protocol) = _mip001Slot0(pid);

        if (cfg.restingLiq > 0) {
            _modifyLiqAndSettle(
                lpOwner, key, cfg.restingLo, cfg.restingHi, -int256(uint256(cfg.restingLiq)), ANCHOR_SALT
            );
            cfg.restingLiq = 0;
        }

        bool canTeleport = targetSp != curSp
            && (params.zeroForOne ? (params.sqrtPriceLimitX96 < targetSp) : (params.sqrtPriceLimitX96 > targetSp));
        if (canTeleport) {
            int256 sd = IPoolManagerV3H(POOL_MANAGER).swap(
                key, SwapParams(targetSp < curSp, -1, targetSp), ""
            );
            _settlePair(lpOwner, key, sd);
            (curSp, curTick, protocol) = _mip001Slot0(pid);
        }

        // ── 3. MATERIALIZE 100% PURE ONE-SIDED JIT WALL FROM TENANT ERC-6909 BALANCE ──
        uint256 bal0 = vaultBalance[lpOwner][key.currency0];
        uint256 bal1 = vaultBalance[lpOwner][key.currency1];

        int24 matLo;
        int24 matHi;
        if (params.zeroForOne) {
            matHi = _floorTick(curTick, key.tickSpacing);
            matLo = matHi - cfg.halfWidthTicks;
        } else {
            matLo = _ceilTick(curTick, key.tickSpacing);
            matHi = matLo + cfg.halfWidthTicks;
        }
        uint128 jitL;
        uint160 sa = _getSqrtRatioAtTick(matLo);
        uint160 sb = _getSqrtRatioAtTick(matHi);
        {
            if (sb > sa) {
                uint16 hc = cfg.haircutBps;
                if (params.zeroForOne && bal1 > 0) {
                    jitL = uint128((_liqForAmount1(sa, sb, bal1) * uint256(hc)) / 10_000);
                } else if (!params.zeroForOne && bal0 > 0) {
                    jitL = uint128((_liqForAmount0(sa, sb, bal0) * uint256(hc)) / 10_000);
                }
            }
        }

        if (jitL == 0) revert InsufficientOmnibusSide();

        uint256 maxPost = uint256(cfg.maxPostDriftBps);
        // ── 4. UNCONDITIONAL LVR FLOOR + SYMMETRIC EXACT-IN/EXACT-OUT SIZE-CONVEX + OVERSHOOT FEE ──
        bool spokeC0 = cfg.spokeIsCurrency0;
        bool isRecycling = spokeC0 ? (!params.zeroForOne) : params.zeroForOne;
        (uint24 fRep, uint24 fOver) = _computeBaseAndOvershootFloors(pid, cfg, params.zeroForOne, isRecycling, curSp, refSp);

        uint24 feePips = _computeDynamicSizeAndOvershootFee(
            params.amountSpecified,
            params.zeroForOne,
            isRecycling,
            spokeC0,
            cfg.sizeConvexKPips,
            cfg.maxFeePips,
            cfg.maxSpokeAcquireRaw,
            curSp,
            spokeC0 ? bal0 : bal1,
            fRep,
            fOver
        );

        // MIP-001. Direct flagship V3 anchors only. Skip bitmap-word
        // crossings. A zero-liquidity gap to the wall consumes no input.
        bool down = params.zeroForOne;
        if (params.amountSpecified < 0 && protocol == 0 && block.chainid == 8453
            && !inv && !spokeC0 && !cfg.weekendOnly && !cfg.comexAirGapEnabled
            && !blackoutConfigs[pid].enabled && key.currency0 == BASE_WETH
            && ((key.currency1 == BASE_AERO && anchor == 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf)
                || (key.currency1 == BASE_TAO && anchor == 0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A))
            && (down ? curSp >= sb : curSp <= sa)
            && _mip001SameWord(matLo, matHi, key.tickSpacing)) {
            uint256 result = arc.select(
                ArcWall.Mip001Wall(down ? sb : sa, down ? sa : sb, jitL, uint256(-params.amountSpecified), down),
                spotSp, feePips, cfg.maxFeePips, params.sqrtPriceLimitX96, refSp, maxPost
            );
            feePips = uint24(result);
            jitL = uint128(result >> 24);
            uint160 certified = uint160(result >> 152);
            // Retain the shortest aligned prefix whose far boundary lies
            // strictly past the user limit. A reachable boundary stays funded.
            uint160 limit=params.sqrtPriceLimitX96;
            // Each step floors net input, so the sum cannot exceed the
            // whole-order net. In a wall with at least jitL throughout, the
            // furthest reachable root is bounded by a single uninterrupted
            // step using only jitL. Rounding at intermediate steps consumes
            // extra input. Earlier trades in the gap can only reduce reach.
            uint256 gross=uint256(-params.amountSpecified);
            if (certified != 0) {
                if (down ? certified>limit : certified<limit) limit=certified;
            } else if (gross<=type(uint96).max && jitL!=0 && sb<=type(uint112).max) {
                uint256 net=gross*(1_000_000-uint256(feePips))/1_000_000;
                if (down) {
                    uint256 scale=uint256(jitL)<<96;
                    uint256 end=_mulDivUp(scale,sb,scale+net*sb);
                    if (end>limit) limit=uint160(end);
                } else {
                    uint256 end=sa+(net<<96)/jitL;
                    if (end<limit) limit=uint160(end);
                }
            }
            int24 spacing=key.tickSpacing;
            if ((down ? limit>sa : limit<sb) && matHi-matLo>spacing
                && (matHi-matLo)%spacing==0) {
                int24 left=1;
                int24 right=(matHi-matLo)/spacing;
                while (left<right) {
                    int24 mid=(left+right)/2;
                    uint160 edge=_getSqrtRatioAtTick(down ? matHi-mid*spacing : matLo+mid*spacing);
                    if (down ? limit>edge : limit<edge) right=mid;
                    else left=mid+1;
                }
                if (down) matLo=matHi-left*spacing;
                else matHi=matLo+left*spacing;
            }
        }
        _modifyLiqAndSettle(lpOwner, key, matLo, matHi, int256(uint256(jitL)), JIT_SALT);

        assembly ("memory-safe") {
            // Exactly 512 bits. The nonzero JIT liquidity itself is the active flag.
            // word A = L128 | lo24 | hi24 | drift16 | low64(root)
            // word B = high96(root) | owner160
            let state := or(and(jitL, 0xffffffffffffffffffffffffffffffff), shl(128, and(matLo, 0xffffff)))
            state := or(state, shl(152, and(matHi, 0xffffff)))
            state := or(state, shl(176, and(maxPost, 0xffff)))
            tstore(TSLOT_JIT_STATE, or(state, shl(192, refSp)))
            tstore(TSLOT_ANCHOR_SP, or(shl(96, lpOwner), shr(64, and(refSp, 0xffffffffffffffffffffffffffffffffffffffff))))
        }

        return (this.beforeSwap.selector, 0, feePips | OVERRIDE_FEE_FLAG);
    }

    function afterSwap(address sender, PoolKey calldata key, SwapParams calldata, int256, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        if (sender == address(this)) return (this.afterSwap.selector, 0);

        int24 matLo;
        int24 matHi;
        uint128 jitL;
        uint160 anchorSp;
        uint256 maxPostDrift;
        address lpOwner;
        assembly ("memory-safe") {
            let st := tload(TSLOT_JIT_STATE)
            let aux := tload(TSLOT_ANCHOR_SP)
            jitL := and(st, 0xffffffffffffffffffffffffffffffff)
            matLo := signextend(2, shr(128, st))
            matHi := signextend(2, shr(152, st))
            maxPostDrift := and(shr(176, st), 0xffff)
            anchorSp := or(shr(192, st), shl(64, and(aux, 0xffffffffffffffffffffffff)))
            lpOwner := shr(96, aux)
            tstore(TSLOT_JIT_STATE, 0)
            tstore(TSLOT_ANCHOR_SP, 0)
        }

        bytes32 pid = computePoolId(key);
        if (jitL > 0) {
            _modifyLiqAndSettle(lpOwner, key, matLo, matHi, -int256(uint256(jitL)), JIT_SALT);

            (uint160 postSp, int24 postTick) = readPoolSlot0(pid);
            if (_driftBps(postSp, anchorSp) > maxPostDrift) {
                revert Slot0AnchorDriftExceeded(postSp, anchorSp);
            }

            OmnibusV3Config storage cfg = poolConfigs[pid];
            (int24 newLo, int24 newHi, uint128 newLiq) = _computeRestingAnchor(
                key.currency0, key.currency1, key.tickSpacing, cfg.spokeIsCurrency0, cfg.halfWidthTicks, cfg.restingHubSeedRaw, postTick, postSp, lpOwner
            );
            if (newLiq > 0) {
                _modifyLiqAndSettle(lpOwner, key, newLo, newHi, int256(uint256(newLiq)), ANCHOR_SALT);
                cfg.restingLo = newLo;
                cfg.restingHi = newHi;
                cfg.restingLiq = newLiq;
            } else {
                cfg.restingLiq = 0;
            }
        }

        _flush(key);
        return (this.afterSwap.selector, 0);
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  INTERNAL RESTING ANCHOR, LVR FLOOR & PIECEWISE INVERSE-ROUTING FEE MATH
    // ═══════════════════════════════════════════════════════════════════════════

    ArcWall private immutable arc;

    // The manager validates positive spacing and aligned endpoints on mint.
    function _mip001SameWord(int24 lo, int24 hi, int24 spacing) internal pure returns (bool same) {
        assembly ("memory-safe") {
            let k := signextend(2, spacing)
            same := eq(sar(8, sdiv(signextend(2, lo), k)), sar(8, sdiv(signextend(2, hi), k)))
        }
    }

    function _computeBaseAndOvershootFloors(
        bytes32 pid,
        OmnibusV3Config storage cfg,
        bool zeroForOne,
        bool isRecycling,
        uint160 curSp,
        uint160 refSp
    ) internal view returns (uint24 fRep, uint24 fOver) {
        uint24 baseSideFee = isRecycling ? cfg.recycleFeePips : cfg.acqFeePips;
        uint24 maxFee = cfg.maxFeePips;
        uint256 directionalGapPips = 0;
        if (zeroForOne && curSp > refSp) {
            directionalGapPips = (uint256(curSp - refSp) * 2_100_000) / uint256(curSp);
        } else if (!zeroForOne && refSp > curSp) {
            directionalGapPips = (uint256(refSp - curSp) * 2_100_000) / uint256(curSp);
        }

        uint256 floorSum = uint256(baseSideFee) + directionalGapPips;
        uint24 lvrFloorPips = uint24(floorSum > maxFee ? maxFee : floorSum);
        uint24 candidateFee = baseSideFee;

        BlackoutSchedule storage bs = blackoutConfigs[pid];
        if (bs.enabled) {
            uint256 sow = currentSecOfWeek();
            if (sow >= WEEKEND_OPEN_SEC && sow < COMEX_AIRGAP_START_SEC) {
                candidateFee = bs.blackoutUndercutPips;
                if (bs.enableMeanRevSkew && bs.friCloseSqrtP > 0) {
                    uint256 devBps = _driftBps(refSp, bs.friCloseSqrtP);
                    if (devBps >= uint256(bs.excursionTriggerBps)) {
                        if (refSp > bs.friCloseSqrtP) {
                            candidateFee = zeroForOne ? bs.makerShieldFeePips : bs.makerAccumFeePips;
                        } else {
                            candidateFee = zeroForOne ? bs.makerAccumFeePips : bs.makerShieldFeePips;
                        }
                    }
                }
            }
        }

        // Unconditional LVR floor composition: fRep = max(candidateFee, lvrFloorPips)
        fRep = candidateFee > lvrFloorPips ? candidateFee : lvrFloorPips;
        if (fRep > maxFee) fRep = maxFee;
        uint24 cfgOver = cfg.overshootFeePips;
        fOver = cfgOver > fRep ? cfgOver : fRep;
        if (fOver > maxFee) fOver = maxFee;
    }

    function _computeRestingAnchor(
        address currency0,
        address currency1,
        int24 tickSpacing,
        bool spokeIsCurrency0,
        int24 halfWidthTicks,
        uint256 restingHubSeedRaw,
        int24 curTick,
        uint160 curSp,
        address lpOwner
    ) internal view returns (int24 lo, int24 hi, uint128 liq) {
        int24 fl = _floorTick(curTick, tickSpacing);
        int24 cl = fl + tickSpacing;
        uint256 bal0 = vaultBalance[lpOwner][currency0];
        uint256 bal1 = vaultBalance[lpOwner][currency1];
        uint160 saFl = _getSqrtRatioAtTick(fl);

        // Case A: Straddle [fl, cl] (or exact fl seam when spokeIsCurrency0 && bal0 > 0 && curSp == saFl)
        if (bal0 > 0) {
            lo = fl;
            hi = cl;
            uint160 sbCl = _getSqrtRatioAtTick(cl);

            // Exact spokeIsCurrency0 == true (EURC/USDC) boundary fix when curSp == saFl (curTick == fl):
            // [fl, cl] requires 0 currency1 and satisfies fl <= curTick < cl!
            if (spokeIsCurrency0 && curSp == saFl && sbCl > saFl) {
                uint256 use0 = bal0 / 200;
                if (use0 > 0) {
                    liq = uint128((_liqForAmount0(saFl, sbCl, use0) * 9500) / 10_000);
                    if (liq > 0) return (lo, hi, liq);
                }
            }

            if (bal1 > 0 && sbCl > curSp && curSp > saFl) {
                uint256 use0 = spokeIsCurrency0 ? (bal0 / 200) : _pickSeed(bal0, restingHubSeedRaw);
                uint256 use1 = spokeIsCurrency0 ? _pickSeed(bal1, restingHubSeedRaw) : (bal1 / 200);
                if (use0 > 0 && use1 > 0) {
                    uint256 l0 = _liqForAmount0(curSp, sbCl, use0);
                    uint256 l1 = _liqForAmount1(saFl, curSp, use1);
                    liq = uint128(((l0 < l1 ? l0 : l1) * 9500) / 10_000);
                    if (liq > 0) return (lo, hi, liq);
                }
            }
        }

        // Case B: Pure Hub-only resting seed
        if (!spokeIsCurrency0 && bal0 > 0) {
            lo = (saFl == curSp) ? fl : cl;
            hi = lo + halfWidthTicks;
            uint160 sa = (lo == fl) ? saFl : _getSqrtRatioAtTick(lo);
            uint160 sb = _getSqrtRatioAtTick(hi);
            uint256 seed = _pickSeed(bal0, restingHubSeedRaw);
            liq = uint128((_liqForAmount0(sa, sb, seed) * 9500) / 10_000);
            return (lo, hi, liq);
        } else if (spokeIsCurrency0 && bal1 > 0) {
            hi = fl;
            lo = hi - halfWidthTicks;
            uint160 sa = _getSqrtRatioAtTick(lo);
            uint256 seed = _pickSeed(bal1, restingHubSeedRaw);
            liq = uint128((_liqForAmount1(sa, saFl, seed) * 9500) / 10_000);
            return (lo, hi, liq);
        }
        return (fl, cl, 0);
    }

    function _pickSeed(uint256 bal, uint256 restingHubSeedRaw) internal pure returns (uint256 seed) {
        seed = (restingHubSeedRaw > 0 && restingHubSeedRaw < bal) ? restingHubSeedRaw : (bal / 10);
        if (seed == 0) seed = bal;
    }

    function _liqForAmount0(uint160 sa, uint160 sb, uint256 amt0) internal pure returns (uint256) {
        uint256 inter = _mulDiv(uint256(sa), uint256(sb), Q96);
        return _mulDiv(amt0, inter, uint256(sb) - uint256(sa));
    }

    function _liqForAmount1(uint160 sa, uint160 sb, uint256 amt1) internal pure returns (uint256) {
        return _mulDiv(amt1, Q96, uint256(sb) - uint256(sa));
    }

    function _computeDynamicSizeAndOvershootFee(
        int256 amountSpecified,
        bool zeroForOne,
        bool isRecycling,
        bool spokeIsCurrency0,
        uint24 sizeConvexKPips,
        uint24 maxFeePips,
        uint256 maxSpokeAcquireRaw,
        uint160 curSp,
        uint256 curSpokeBal,
        uint24 fRep,
        uint24 fOver
    ) internal pure returns (uint24) {
        if (amountSpecified == 0) return fRep;
        if (amountSpecified == type(int256).min) revert InvalidConfig();

        bool isExactIn = amountSpecified < 0;
        uint256 mag = isExactIn ? uint256(-amountSpecified) : uint256(amountSpecified);

        uint256 netInEst = isExactIn
            ? _mulDiv(mag, PIP_DENOM - uint256(fRep), PIP_DENOM)
            : _scaleByPrice(mag, curSp, !zeroForOne);

        uint256 budget;
        uint24 fEffRep = fRep;
        uint24 fEffOver = fOver;

        if (isRecycling) {
            uint256 netBudget = curSpokeBal == 0 ? 0 : _scaleByPrice(curSpokeBal, curSp, spokeIsCurrency0);
            budget = isExactIn ? _mulDivUp(netBudget, PIP_DENOM, PIP_DENOM - uint256(fRep)) : netBudget;
        } else {
            uint256 remSpoke = maxSpokeAcquireRaw > curSpokeBal ? (maxSpokeAcquireRaw - curSpokeBal) : 0;
            uint256 grossInEst = isExactIn ? mag : _mulDivUp(netInEst, PIP_DENOM, PIP_DENOM - uint256(fRep));

            if (sizeConvexKPips > 0 && maxSpokeAcquireRaw > 0) {
                uint256 ratioWad = grossInEst >= maxSpokeAcquireRaw
                    ? 10_000
                    : _mulDiv(grossInEst, 10_000, maxSpokeAcquireRaw);
                uint256 quadAdd = (uint256(sizeConvexKPips) * ratioWad * ratioWad) / 100_000_000;
                uint256 sumF = uint256(fRep) + quadAdd;
                fEffRep = uint24(sumF > maxFeePips ? maxFeePips : sumF);
            }
            if (fEffRep > fEffOver) fEffOver = fEffRep;
            budget = isExactIn ? remSpoke : _mulDiv(remSpoke, PIP_DENOM - uint256(fEffRep), PIP_DENOM);
        }

        if (isExactIn) {
            return _computePiecewiseExactInFee(mag, budget, fEffRep, fEffOver);
        }
        uint256 netRep = netInEst <= budget ? netInEst : budget;
        uint256 netOver = netInEst > budget ? (netInEst - budget) : 0;
        return _computePiecewiseExactOutFee(netRep, netOver, fEffRep, fEffOver);
    }

    function _computePiecewiseExactInFee(uint256 grossIn, uint256 budget, uint24 fRep, uint24 fOver)
        internal
        pure
        returns (uint24)
    {
        if (fOver <= fRep || grossIn == 0 || grossIn <= budget) return fRep;
        if (budget == 0) return fOver;
        uint256 discount = _mulDiv(budget, uint256(fOver - fRep), grossIn);
        uint256 f = uint256(fOver) - discount;
        if (f < fRep) f = fRep;
        if (f > fOver) f = fOver;
        return uint24(f);
    }

    function _computePiecewiseExactOutFee(uint256 netRepair, uint256 netOver, uint24 fRep, uint24 fOver)
        internal
        pure
        returns (uint24)
    {
        if (fOver <= fRep || netOver == 0) return fRep;
        if (netRepair == 0) return fOver;
        uint256 netTotal = netRepair + netOver;
        uint256 grossRep = _mulDivUp(netRepair, PIP_DENOM, PIP_DENOM - uint256(fRep));
        uint256 grossOver = _mulDivUp(netOver, PIP_DENOM, PIP_DENOM - uint256(fOver));
        uint256 targetGross = grossRep + grossOver;
        if (targetGross <= netTotal) return fRep;
        uint256 f = _mulDivUp(targetGross - netTotal, PIP_DENOM, targetGross);
        if (f < fRep) f = fRep;
        if (f > fOver) f = fOver;
        return uint24(f);
    }

    function _scaleByPrice(uint256 amt, uint160 sp, bool mulByP) internal pure returns (uint256) {
        if (amt == 0) return 0;
        if (mulByP) {
            return _mulDiv(_mulDiv(amt, uint256(sp), Q96), uint256(sp), Q96);
        }
        return _mulDiv(_mulDiv(amt, Q96, uint256(sp)), Q96, uint256(sp));
    }

    function _readV3SpotSqrtP(address v3Anchor, bool invert) internal view returns (uint160 sp) {
        bytes4 sel = IV3AnchorDual.slot0.selector;
        assembly ("memory-safe") {
            mstore(0x00, sel)
            let ok := staticcall(gas(), v3Anchor, 0x00, 0x04, 0x00, 0x20)
            if and(ok, gt(returndatasize(), 31)) {
                sp := and(mload(0x00), 0xffffffffffffffffffffffffffffffffffffffff)
            }
        }
        if (sp == 0 || !invert) return sp;
        uint256 inv = (uint256(1) << 192) / uint256(sp);
        return inv > type(uint160).max ? 0 : uint160(inv);
    }

    function _readV3TwapSqrtP(address v3Anchor, bool invert, uint32 secAgo) internal view returns (uint160) {
        bytes4 sel = IV3AnchorDual.observe.selector;
        int56 tickCum0;
        int56 tickCum1;
        bool valid;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(0x40, add(ptr, 0xa0))
            mstore(ptr, sel)
            mstore(add(ptr, 0x04), 0x20)
            mstore(add(ptr, 0x24), 2)
            mstore(add(ptr, 0x44), secAgo)
            mstore(add(ptr, 0x64), 0)
            let ok := staticcall(gas(), v3Anchor, ptr, 0x84, 0x00, 0x00)
            if and(ok, gt(returndatasize(), 0x9f)) {
                returndatacopy(ptr, 0x00, 0x20)
                let off := mload(ptr)
                if and(lt(off, returndatasize()), iszero(gt(0x60, sub(returndatasize(), off)))) {
                    returndatacopy(ptr, off, 0x60)
                    if gt(mload(ptr), 1) {
                        tickCum0 := signextend(6, mload(add(ptr, 0x20)))
                        tickCum1 := signextend(6, mload(add(ptr, 0x40)))
                        valid := 1
                    }
                }
            }
        }
        if (!valid) return 0;
        int56 delta = tickCum1 - tickCum0;
        int56 dur = int56(uint56(secAgo));
        int24 twapTick = int24(delta / dur);
        if (delta < 0 && (delta % dur) != 0) twapTick -= 1;
        return _getSqrtRatioAtTick(invert ? -twapTick : twapTick);
    }

    function _driftBps(uint160 spA, uint160 spB) internal pure returns (uint256) {
        if (spB == 0) return type(uint256).max;
        uint256 diff = spA > spB ? uint256(spA - spB) : uint256(spB - spA);
        return (diff * 20_000) / uint256(spB);
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  POOLMANAGER UNLOCK CALLBACK & TENANT-ISOLATED ERC-6909 ACCOUNTING
    // ═══════════════════════════════════════════════════════════════════════════

    function _unlockAction(
        uint8 act,
        address lpOwner,
        bytes32 pid,
        address currency,
        uint256 amount,
        address recipient,
        int24 lo,
        int24 hi,
        uint128 rLiq
    ) internal {
        address manager=POOL_MANAGER;
        assembly ("memory-safe") {
            let meta := or(
                and(act, 0xff),
                or(shl(8, and(lo, 0xffffff)), or(shl(32, and(hi, 0xffffff)), shl(56, rLiq)))
            )
            // Loom. PM echoes the six-word command in unlockCallback. Store
            // only a one-use commitment. Withdrawal results keep their own slots.
            let p:=mload(0x40)
            mstore(p,shl(224,0x48c89491))
            mstore(add(p,4),32)
            mstore(add(p,36),192)
            let q:=add(p,68)
            mstore(q,meta)
            mstore(add(q,32),and(lpOwner,0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(q,64),pid)
            mstore(add(q,96),and(currency,0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(q,128),amount)
            mstore(add(q,160),and(recipient,0xffffffffffffffffffffffffffffffffffffffff))
            let ticket:=keccak256(q,192)
            if or(iszero(ticket),tload(TSLOT_ULK_META)) { revert(0,0) }
            tstore(TSLOT_ULK_META,ticket)
            if iszero(call(gas(),manager,0,p,260,0,0)) {
                returndatacopy(p,0,returndatasize())
                revert(p,returndatasize())
            }
            if tload(TSLOT_ULK_META) { revert(0,0) }
        }
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        uint8 act;
        address lpOwner;
        bytes32 pid;
        address currency;
        uint256 amount;
        address recipient;
        int24 lo;
        int24 hi;
        uint128 rLiq;
        assembly ("memory-safe") {
            if iszero(eq(data.length,192)) { revert(0,0) }
            let p:=mload(0x40)
            calldatacopy(p,data.offset,192)
            let ticket:=tload(TSLOT_ULK_META)
            if or(iszero(ticket),xor(ticket,keccak256(p,192))) { revert(0,0) }
            let meta:=mload(p)
            tstore(TSLOT_ULK_META, 0)
            act := and(meta, 0xff)
            lo := signextend(2, and(shr(8, meta), 0xffffff))
            hi := signextend(2, and(shr(32, meta), 0xffffff))
            rLiq := and(shr(56, meta), 0xffffffffffffffffffffffffffffffff)
            lpOwner := mload(add(p,32))
            pid := mload(add(p,64))
            currency := mload(add(p,96))
            amount := mload(add(p,128))
            recipient := mload(add(p,160))
        }
        if (act == 0) revert Unauthorized();

        if (act == ACT_DEPOSIT_6909) {
            if (currency == address(0)) {
                IPoolManagerV3H(POOL_MANAGER).settle{value: amount}();
            } else {
                IPoolManagerV3H(POOL_MANAGER).sync(currency);
                _safeTransferFrom(currency, lpOwner, POOL_MANAGER, amount);
                if (IPoolManagerV3H(POOL_MANAGER).settle() != amount) revert TransferFailed();
            }
            _claim(currency, amount, true);
            vaultBalance[lpOwner][currency] += amount;
        } else if (pid == bytes32(0) && act == ACT_WITHDRAW_6909) {
            _burnAndTake(lpOwner, currency, amount, recipient, 0);
        } else {
            PoolKey memory key = _loadPoolKey(pid);
            if (act == ACT_SEED_ANCHOR) {
                _modifyLiqAndSettle(lpOwner, key, lo, hi, int256(uint256(rLiq)), ANCHOR_SALT);
                _flush(key);
            } else {
                if (rLiq > 0) {
                    _modifyLiqAndSettle(lpOwner, key, lo, hi, -int256(uint256(rLiq)), ANCHOR_SALT);
                }
                if (act == ACT_WITHDRAW_6909) {
                    // Split the removal credit into the requested currency and its sibling.
                    // Only the residual after the payout needs conversion to or from claims.
                    int256 pair;
                    assembly ("memory-safe") {
                        pair := tload(FLOW0)
                        tstore(FLOW0, 0)
                    }
                    bool first = currency == key.currency0;
                    _convert(first ? key.currency1 : key.currency0, first ? int128(pair) : pair >> 128);
                    uint256 credit = uint256(first ? pair >> 128 : int256(int128(pair)));
                    if (credit > amount) {
                        _claim(currency, credit - amount, true);
                        credit = amount;
                    }
                    _burnAndTake(lpOwner, currency, amount, recipient, credit);
                } else if (act == ACT_WITHDRAW_ALL) {
                    uint256 amt0 = vaultBalance[lpOwner][key.currency0];
                    uint256 amt1 = vaultBalance[lpOwner][key.currency1];
                    // A positive anchor payout is already a PM credit. Only free claims need burning.
                    int256 pair;
                    assembly ("memory-safe") {
                        pair := tload(FLOW0)
                        tstore(FLOW0,0)
                    }
                    if (amt0 > 0) _burnAndTake(lpOwner, key.currency0, amt0, recipient, uint128(int128(pair >> 128)));
                    if (amt1 > 0) _burnAndTake(lpOwner, key.currency1, amt1, recipient, uint128(int128(pair)));
                    assembly ("memory-safe") {
                        tstore(TSLOT_ULK_CURRENCY, amt0)
                        tstore(TSLOT_ULK_AMOUNT, amt1)
                    }
                }
            }
        }
        return "";
    }

    function _modifyLiqAndSettle(
        address lpOwner,
        PoolKey memory key,
        int24 lo,
        int24 hi,
        int256 liqDelta,
        bytes32 salt
    ) internal {
        // Same ABI prefix as the Ethereum single-cell manager. Copy the five
        // canonical in-memory key words, followed by four parameters and empty bytes.
        address manager = POOL_MANAGER;
        int256 d;
        assembly ("memory-safe") {
            let p:=mload(0x40)
            mstore(p,shl(224,0x5a6bcfda))
            mcopy(add(p,4),key,160)
            mstore(add(p,164),signextend(2,lo))
            mstore(add(p,196),signextend(2,hi))
            mstore(add(p,228),liqDelta)
            mstore(add(p,260),salt)
            mstore(add(p,292),320)
            mstore(add(p,324),0)
            if iszero(call(gas(),manager,0,p,356,0,64)) {
                returndatacopy(p,0,returndatasize())
                revert(p,returndatasize())
            }
            if lt(returndatasize(),64) { revert(0,0) }
            d:=mload(0)
        }
        _settlePair(lpOwner, key, d);
    }

    function _settlePair(address lpOwner, PoolKey memory key, int256 d) internal {
        // Both lanes belong to the same JIT frame. Issue one snapshot and one publish.
        int256 prior;
        assembly ("memory-safe") { prior := tload(FLOW0) }
        int256 x = _stage(prior >> 128, lpOwner, key.currency0, d >> 128);
        int256 y = _stage(int128(prior), lpOwner, key.currency1, int128(d));
        assembly ("memory-safe") {
            tstore(FLOW0, or(shl(128, x), and(y, 0xffffffffffffffffffffffffffffffff)))
        }
    }

    function _burnAndTake(address lpOwner, address currency, uint256 amount, address recipient, uint256 credit) internal {
        if (vaultBalance[lpOwner][currency] < amount) revert InsufficientOmnibusSide();
        vaultBalance[lpOwner][currency] -= amount;
        if (amount != credit) _claim(currency, amount-credit, false);
        address manager=POOL_MANAGER;
        assembly ("memory-safe") {
            let p:=mload(0x40)
            mstore(p,shl(224,0x0b0d9c09))
            mstore(add(p,4),and(currency,0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(p,36),and(recipient,0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(p,68),amount)
            if iszero(call(gas(),manager,0,p,100,0,0)) {
                returndatacopy(p,0,returndatasize())
                revert(p,returndatasize())
            }
        }
    }

    // Check and update each tenant at every prefix. Net only physical claim conversions.
    function _stage(int256 prior, address owner, address token, int256 delta) internal returns (int256) {
        if (delta == 0) return prior;
        if (delta == type(int128).min) revert InsufficientOmnibusSide();
        uint256 available = vaultBalance[owner][token];
        // delta is an int128 lane. Unsigned wrap must agree with its sign.
        unchecked {
            uint256 next = available + uint256(delta);
            if ((next < available) != (delta < 0)) revert InsufficientOmnibusSide();
            vaultBalance[owner][token] = next;
            int256 net = prior + delta;
            if (net != int128(net) || net == type(int128).min) {
                _convert(token, prior);
                net = delta;
            }
            return net;
        }
    }

    function _flush(PoolKey memory k) internal {
        int256 pair;
        assembly ("memory-safe") {
            pair := tload(FLOW0)
            tstore(FLOW0, 0)
        }
        _convert(k.currency0, pair >> 128);
        _convert(k.currency1, int128(pair));
    }

    function _convert(address token, int256 d) internal {
        unchecked {
            if (d != 0) _claim(token, uint256(d > 0 ? d : -d), d > 0);
        }
    }

    function _claim(address currency, uint256 amount, bool credit) internal {
        address pm = POOL_MANAGER;
        bytes4 selector = credit ? IPoolManagerV3H.mint.selector : IPoolManagerV3H.burn.selector;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 4), address())
            mstore(add(ptr, 36), and(currency, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 68), amount)
            if iszero(extcodesize(pm)) { revert(0, 0) }
            if iszero(call(gas(), pm, 0, ptr, 100, 0, 0)) {
                returndatacopy(ptr, 0, returndatasize())
                revert(ptr, returndatasize())
            }
        }
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amt) internal {
        bool success;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), from)
            mstore(add(ptr, 36), to)
            mstore(add(ptr, 68), amt)
            let ok := call(gas(), token, 0, ptr, 100, 0x00, 0x20)
            success := and(ok, or(iszero(returndatasize()), and(gt(returndatasize(), 31), eq(mload(0x00), 1))))
        }
        if (!success) revert TransferFailed();
    }

    // ═══════════════════════════════════════════════════════════════════════════
    //  Q64.96 TICK & LIQUIDITY MATH
    // ═══════════════════════════════════════════════════════════════════════════

    function _getAmount0ForLiquidity(uint160 sqrtA, uint160 sqrtB, uint128 liq) internal pure returns (uint256) {
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);
        if (sqrtA == 0 || liq == 0) return 0;
        return _mulDiv(uint256(liq) << 96, uint256(sqrtB) - uint256(sqrtA), uint256(sqrtB)) / uint256(sqrtA);
    }

    function _getAmount1ForLiquidity(uint160 sqrtA, uint160 sqrtB, uint128 liq) internal pure returns (uint256) {
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);
        if (liq == 0) return 0;
        return _mulDiv(uint256(liq), uint256(sqrtB) - uint256(sqrtA), Q96);
    }

    function _floorTick(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 q = tick / spacing;
        if (tick < 0 && (tick % spacing) != 0) q -= 1;
        return q * spacing;
    }

    function _ceilTick(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 fl = _floorTick(tick, spacing);
        return fl == tick ? fl : fl + spacing;
    }

    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 z) {
        z = _mulDiv(a, b, d);
        assembly ("memory-safe") {
            if mulmod(a, b, d) { z := add(z, 1) }
        }
    }

    function _mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 result) {
        assembly ("memory-safe") {
            let prod0
            let prod1
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            if iszero(prod1) {
                if iszero(d) { revert(0, 0) }
                result := div(prod0, d)
            }
            if prod1 {
                if iszero(gt(d, prod1)) { revert(0, 0) }
                let remainder := mulmod(a, b, d)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
                let twos := and(sub(0, d), d)
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
                prod0 := or(prod0, mul(prod1, twos))
                let inv := xor(mul(3, d), 2)
                for { let k := 0 } lt(k, 6) { k := add(k, 1) } {
                    inv := mul(inv, sub(2, mul(d, inv)))
                }
                result := mul(prod0, inv)
            }
        }
    }

    function _getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            uint256 ratio = (absTick & 0x1) != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
            // Same Q128 factors and multiply order, unrolled to free space for the fee solver.
            assembly ("memory-safe") {
                if and(absTick, 0x2) { ratio := shr(128, mul(ratio, 0xfff97272373d413259a46990580e213a)) }
                if and(absTick, 0x4) { ratio := shr(128, mul(ratio, 0xfff2e50f5f656932ef12357cf3c7fdcc)) }
                if and(absTick, 0x8) { ratio := shr(128, mul(ratio, 0xffe5caca7e10e4e61c3624eaa0941cd0)) }
                if and(absTick, 0x10) { ratio := shr(128, mul(ratio, 0xffcb9843d60f6159c9db58835c926644)) }
                if and(absTick, 0x20) { ratio := shr(128, mul(ratio, 0xff973b41fa98c081472e6896dfb254c0)) }
                if and(absTick, 0x40) { ratio := shr(128, mul(ratio, 0xff2ea16466c96a3843ec78b326b52861)) }
                if and(absTick, 0x80) { ratio := shr(128, mul(ratio, 0xfe5dee046a99a2a811c461f1969c3053)) }
                if and(absTick, 0x100) { ratio := shr(128, mul(ratio, 0xfcbe86c7900a88aedcffc83b479aa3a4)) }
                if and(absTick, 0x200) { ratio := shr(128, mul(ratio, 0xf987a7253ac413176f2b074cf7815e54)) }
                if and(absTick, 0x400) { ratio := shr(128, mul(ratio, 0xf3392b0822b70005940c7a398e4b70f3)) }
                if and(absTick, 0x800) { ratio := shr(128, mul(ratio, 0xe7159475a2c29b7443b29c7fa6e889d9)) }
                if and(absTick, 0x1000) { ratio := shr(128, mul(ratio, 0xd097f3bdfd2022b8845ad8f792aa5825)) }
                if and(absTick, 0x2000) { ratio := shr(128, mul(ratio, 0xa9f746462d870fdf8a65dc1f90e061e5)) }
                if and(absTick, 0x4000) { ratio := shr(128, mul(ratio, 0x70d869a156d2a1b890bb3df62baf32f7)) }
                if and(absTick, 0x8000) { ratio := shr(128, mul(ratio, 0x31be135f97d08fd981231505542fcfa6)) }
                if and(absTick, 0x10000) { ratio := shr(128, mul(ratio, 0x9aa508b5b7a84e1c677de54f3e99bc9)) }
                if and(absTick, 0x20000) { ratio := shr(128, mul(ratio, 0x5d6af8dedb81196699c329225ee604)) }
                if and(absTick, 0x40000) { ratio := shr(128, mul(ratio, 0x2216e584f5fa1ea926041bedfe98)) }
                if and(absTick, 0x80000) { ratio := shr(128, mul(ratio, 0x48a170391f7dc42444e8fa2)) }
            }
            assembly ("memory-safe") {
                if sgt(signextend(2, tick), 0) { ratio := div(not(0), ratio) }
                sqrtPriceX96 := add(shr(32, ratio), iszero(iszero(and(ratio, 0xffffffff))))
            }
        }
    }

    /// Find the tick by a Q16 log2 estimate and certify against the exact forward map.
    /// Both extreme sentinel ranges retain the previous saturating inverse.
    function _getTickAtSqrtRatio(uint160 sqrtPriceX96) internal pure returns (int24 tick) {
        assembly ("memory-safe") {
            let x := and(sqrtPriceX96,0xffffffffffffffffffffffffffffffffffffffff)
            let r := x
            let k := 0
            for {let step := 128} step {step := shr(1,step)} {
                if shr(step,r) { r := shr(step,r) k := add(k,step) }
            }
            // 127-bit binary point keeps every square below 2^256.
            r := shr(32,shl(sub(159,k),x))
            let z := sub(k,96)
            for {let i := 16} i {i := sub(i,1)} {
                r := shr(127,mul(r,r))
                let bit := shr(128,r)
                z := add(add(z,z),bit)
                r := shr(bit,r)
            }
            // floor(2^64 * 2 / log2(1.0001)). Arithmetic shift floors negatives.
            tick := sar(80,mul(z,255738958999603826347140))
            if slt(tick,sub(0,887272)) { tick := sub(0,887272) }
            if sgt(tick,887272) { tick := 887272 }
        }
        unchecked {
            while (tick > -887272 && _getSqrtRatioAtTick(tick) > sqrtPriceX96) --tick;
            while (tick < 887272 && _getSqrtRatioAtTick(tick+1) <= sqrtPriceX96) ++tick;
        }
    }
}

/// Isolated Base research. Immutable stateless solver. No token access.
import {Dividend} from "./libs/Dividend.sol";
import {TicketMath} from "./libs/TicketMath.sol";

contract ArcWall {
    uint256 constant Q96=1<<96;
    uint256 constant PIP_DENOM=1_000_000;
    struct Mip001Wall {
        uint256 start;
        uint256 edge;
        uint256 liquidity;
        uint256 gross;
        bool down;
    }

    function _mip001Step(Mip001Wall memory w, uint256 fee)
        internal pure returns (uint256 out, uint256 post)
    {
        unchecked {
            uint256 n = w.gross * (PIP_DENOM - fee) / PIP_DENOM;
            uint256 a = w.liquidity << 96;
            uint256 s = w.start;
            if (w.down) {
                post = _mulDivUp(a, s, a + n * s);
                if (post > w.edge) out = _mulDiv(w.liquidity, s - post, Q96);
            } else {
                post = s + (n << 96) / w.liquidity;
                if (post < w.edge) out = _mulDiv(a, post - s, post) / s;
            }
        }
    }

    // Greatest pip fee still reaching a raw output known to be achievable.
    function _mip001Ceiling(Mip001Wall memory w, uint256 target) internal pure returns (uint256) {
        unchecked {
            uint256 s = w.start;
            uint256 a = w.liquidity << 96;
            uint256 net;
            if (w.down) {
                uint256 dz = _mulDivUp(target, Q96, w.liquidity);
                net = _mulDivUp(a, dz, s * (s - dz));
            } else {
                uint256 next = _mulDivUp(a, s, a - target * s);
                net = _mulDivUp(w.liquidity, next - s, Q96);
            }
            return (w.gross - net) * PIP_DENOM / w.gross;
        }
    }

    // Maximize (Y-y)(y-R) by comparing the neighbors of the raw midpoint.
    function _mip001Fee(
        Mip001Wall memory w, uint160 spot, uint24 base, uint24 cap,
        uint160 limit, uint160 refSp, uint256 maxDrift
    ) internal pure returns (uint24) {
        // Caller supplies aligned nonzero TickMath roots, registered fee cap,
        // nonzero uint128 liquidity, positive exact input and live reference.
        unchecked {
            if (base >= cap || w.gross > type(uint112).max
                || (w.start | uint256(spot)) >> 128 != 0 || w.start >> 64 == 0 || spot >> 64 == 0) return base;
            (uint256 original, uint256 end) = _mip001Step(w, base);
            if (original == 0 || original > uint256(uint128(type(int128).max))
                || (w.down ? end <= limit : end >= limit)
                || _driftBps(uint160(end), refSp) > maxDrift) return base;

            uint256 net = w.gross * 997 / 1000;
            uint256 square = uint256(spot) * spot;
            uint256 rival = w.down ? _mulDiv(net, square, 1 << 192) : _mulDiv(net, 1 << 192, square);
            if (rival + 1 >= original) return base;
            uint256 sum = original + rival;
            uint256 f = _mip001Ceiling(w, (sum + 1) >> 1);
            if (f > cap) f = cap;
            (uint256 paid, uint256 post) = _mip001Step(w, f);
            if (f < cap) {
                (uint256 other, uint256 next) = _mip001Step(w, f + 1);
                if (other > rival && paid + other > sum) {
                    ++f;
                    paid = other;
                    post = next;
                }
            }
            if (paid >= original || paid <= rival
                || _driftBps(uint160(post), refSp) > maxDrift) return base;
            return uint24(f);
        }
    }

    function _driftBps(uint160 spA, uint160 spB) internal pure returns (uint256) {
        if (spB == 0) return type(uint256).max;
        uint256 diff = spA > spB ? uint256(spA - spB) : uint256(spB - spA);
        return (diff * 20_000) / uint256(spB);
    }
    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 z) {
        z = _mulDiv(a, b, d);
        assembly ("memory-safe") {
            if mulmod(a, b, d) { z := add(z, 1) }
        }
    }

    function _mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 result) {
        assembly ("memory-safe") {
            let prod0
            let prod1
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            if iszero(prod1) {
                if iszero(d) { revert(0, 0) }
                result := div(prod0, d)
            }
            if prod1 {
                if iszero(gt(d, prod1)) { revert(0, 0) }
                let remainder := mulmod(a, b, d)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
                let twos := and(sub(0, d), d)
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
                prod0 := or(prod0, mul(prod1, twos))
                let inv := xor(mul(3, d), 2)
                for { let k := 0 } lt(k, 6) { k := add(k, 1) } {
                    inv := mul(inv, sub(2, mul(d, inv)))
                }
                result := mul(prod0, inv)
            }
        }
    }


    // Keep the Bargain output and shift as much of its spread as possible
    // into wall curvature. Recheck the discrete swap before changing anything.
    // The upper field certifies a whole-order bound for this exact (fee, L).
    // Unrepresentable endpoints and early returns use the independent bound.
    function _pack(uint24 fee, uint128 liquidity, uint256 end) internal pure returns (uint256) {
        return uint256(fee) | (uint256(liquidity) << 24)
            | (end <= type(uint104).max ? end << 152 : 0);
    }

    function select(Mip001Wall memory w, uint160 spot, uint24 base, uint24 cap,
                    uint160 limit, uint160 refSp, uint256 maxDrift)
        external pure returns (uint256)
    {
        uint24 f = _mip001Fee(w,spot,base,cap,limit,refSp,maxDrift);
        uint128 l = uint128(w.liquidity);
        uint256 x = w.gross;
        uint256 s = w.start;
        if (f<=base || x>=1<<70 || l>=1<<80 || s>=1<<104 || w.edge>=1<<104)
            return _pack(f,l,0);
        (uint256 target,uint256 post) = _mip001Step(w,f);
        // At equal continuous output the final root scales with the net
        // input (ascending) or its reciprocal (descending).
        uint256 m = x*(PIP_DENOM-f)/PIP_DENOM;
        uint256 edge = w.down ? (w.edge>limit ? w.edge : limit)
                              : (w.edge<limit ? w.edge : limit);
        uint256 bound = w.down ? (m*post-1)/edge : (m*edge-1)/post;
        if (bound<=m) return _pack(f,l,post);
        uint256 g = bound>=x ? base : PIP_DENOM-(bound*PIP_DENOM/x);
        if (g<base) g=base;
        if (g>=f) return _pack(f,l,post);
        uint256 n = x*(PIP_DENOM-g)/PIP_DENOM;
        if (n<=m) return _pack(f,l,post);
        // m,n < 2^70, l < 2^80, s < 2^104. Denominator fits 255 bits.
        uint256 a = m*n*(w.down ? s : Q96);
        uint256 b = (n-m)*l*(w.down ? Q96 : s);
        uint256 v = _mulDivUp(l,a,a+b);
        if (! (v>0 && v<l)) return _pack(f,l,post);
        w.liquidity=v;
        (uint256 paid,uint256 end) = _mip001Step(w,g);
        if (paid!=target || (w.down ? end<=edge : end>=edge) ||
            _driftBps(uint160(end),refSp)>maxDrift) return _pack(f,l,post);
        // A successful ArcWall quote is the control. Keep its wall, and
        // protect strict surplus over the direct fee-adjusted spot ceiling.
        (uint24 projected,uint256 t) = Dividend.quote(
            TicketMath.Quote(uint160(s),uint128(v),x,paid,uint24(g),cap,w.down),cap);
        if (projected>g) {
            (uint256 out,uint256 z)=_mip001Step(w,projected);
            uint256 square=uint256(spot)*spot;
            uint256 net=x*997/1000;
            uint256 rival=w.down ? _mulDiv(net,square,1<<192) : _mulDiv(net,1<<192,square);
            if (out>rival && out<paid && paid-out<=t && (w.down ? z>edge : z<edge)
                && _driftBps(uint160(z),refSp)<=maxDrift) return _pack(projected,uint128(v),z);
        }
        return _pack(uint24(g),uint128(v),end);
    }
}
