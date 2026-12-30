// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "./MizanV2Hook.sol";
import {ModifyLiquidityParams} from "./MizanDynamicFeeHook.sol";
import {MizanDynamicMath} from "./libs/MizanDynamicMath.sol";

interface IPoolManagerPhantom {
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

interface IV3AnchorPhantom {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
}

/// @title MizanPhantomOmnibusHook (v2 — Exploit-Proof, V3-Anchored, 100% Halal)
/// @notice WORLD-FIRST "PHANTOM OMNIBUS" SINGLETON ERC-6909 JUST-IN-TIME LIQUIDITY MULTIPLEXER WITH
///         4-LAYER ON-CHAIN V3 ANCHOR ANTI-DRAG & ANTI-LVR DEFENSE:
/// @dev Hardens v1 against the critical 2-swap `slot0`-drag omnibus-drain exploit while preserving
///      100% pure-spot (`q_k >= 0`, ZERO riba/leverage/borrowing), ZERO `BeforeSwapDelta`, ZERO `GASPRICE`/`BASEFEE`:
///   1. **Per-Pool Live On-Chain Uniswap V3 Anchor (`v3Anchor`, `v3Invert`, `maxDriftBps`)**:
///      Reads canonical live Ethereum Mainnet V3 `slot0()` inside `beforeSwap()` (~2,600 gas, zero keeper needed for
///      base LVR defense!), combined adversarially with keeper `oracleSqrtPriceX96[pid]`.
///   2. **Defense Layer 1 (`InsufficientOmnibusSide`)**: Reverts if `jitL == 0` so an attacker can NEVER push `slot0`
///      across an empty side over the `L = 1,000` liveness dust floor!
///   3. **Defense Layer 2 (Pre-Swap Anchor Drift Circuit Breaker)**: Reverts `Slot0AnchorDriftExceeded` BEFORE
///      materializing a single wei of `jitL` if `|curSqrtP - anchorSqrtP| > maxDriftBps` (e.g. 150 bps) on adverse
///      direction (or `> 2 * maxDriftBps` on either side)!
///   4. **Defense Layer 3 (Post-Swap Anti-Drag Circuit Breaker inside `afterSwap`)**: Verifies post-swap
///      `|postSqrtP - anchorSqrtP| <= maxDriftBps` after reclaiming `-jitL`! No mega-swap can EVER overshoot `jitL`
///      and drag `slot0` across the `L = 1,000` dust floor to `±880,000` even for 1 subcall inside 1 atomic tx!
///   5. **Defense Layer 4 (105% Directional Anchor + Oracle LVR Shield)**: Even inside `<= maxDriftBps`, dynamically
///      charges `baseFeePips + 105% * directionalGap(curSqrtP, refSqrtP)` so stale `slot0` generates positive LP profit!
///
/// Hook Permission Bits (address & 0x3FFF == 0x28C0):
///   BEFORE_INITIALIZE (0x2000) | BEFORE_ADD_LIQUIDITY (0x0800) | BEFORE_SWAP (0x0080) | AFTER_SWAP (0x0040)
contract MizanPhantomOmnibusHook {
    // ── Uniswap v4 Constants ──
    uint24 public constant DYNAMIC_FEE_FLAG = 0x800000;
    uint24 public constant OVERRIDE_FEE_FLAG = 0x400000;
    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6));
    bytes32 internal constant DUST_SALT = bytes32(uint256(1));
    bytes32 internal constant JIT_SALT = bytes32(uint256(2));
    uint256 internal constant Q96 = 1 << 96;

    // EIP-1153 Transient Storage slots (100 gas intra-tx handoff; zero permanent SSTORE on swaps!)
    uint256 internal constant TSLOT_INTERNAL_UNLOCK =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b901;
    uint256 internal constant TSLOT_JIT_ACTIVE =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b902;
    uint256 internal constant TSLOT_JIT_LO =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b903;
    uint256 internal constant TSLOT_JIT_HI =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b904;
    uint256 internal constant TSLOT_JIT_LIQ =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b905;
    uint256 internal constant TSLOT_ANCHOR_SP =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b906;
    uint256 internal constant TSLOT_MAX_DRIFT_BPS =
        0x3a91c4e08f2b67d150c849a2e71b3f65d094a8c12e76b4d90f38a5c21e67b907;

    uint8 internal constant ACT_DEPOSIT_6909 = 1;
    uint8 internal constant ACT_WITHDRAW_6909 = 2;
    uint8 internal constant ACT_SEED_DUST = 3;
    uint8 internal constant ACT_TELEPORT_SLOT0 = 4;

    struct PhantomPoolConfig {
        bool active;
        bool v3Invert;         // true when V3 token0 != WETH (so ETH=c0 sqrtP = 2^192 / v3SqrtP)
        address v3Anchor;      // Canonical live Ethereum Mainnet Uniswap V3 spot pool (MANDATORY!)
        int24 halfWidthTicks;  // e.g. 10 ticks (+/-10 bps ultra-concentrated Split-Book band!)
        uint24 baseFeePips;    // e.g. 150 (1.50 bps) or 300 (3.00 bps on 30bp meadows)
        uint24 maxFeePips;     // e.g. 50_000 (5.00%)
        uint16 haircutBps;     // e.g. 9900 (99.0% of omnibus balance materialized per swap)
        uint16 maxDriftBps;    // e.g. 150 (1.50% hard pre+post-swap anti-drag circuit breaker vs V3 anchor!)
        uint128 dustLiq;       // e.g. 1_000 resting anti-eviction liveness floor
        int24 dustLo;
        int24 dustHi;
    }

    address public immutable POOL_MANAGER;
    address public immutable OWNER;
    address public keeper;
    bool public paused;

    mapping(bytes32 => PhantomPoolConfig) public poolConfigs;
    mapping(bytes32 => uint160) public oracleSqrtPriceX96; // Optional keeper fair sqrtPriceX96 (combined adversarially w/ V3!)

    error Unauthorized();
    error Paused();
    error PoolInactive();
    error InvalidConfig();
    error TransferFailed();
    error InsufficientOmnibusSide();
    error AnchorUnavailable();
    error Slot0AnchorDriftExceeded(uint160 poolSqrtP, uint160 anchorSqrtP);

    event PoolRegistered(bytes32 indexed poolId, address currency0, address currency1, address v3Anchor, uint16 maxDriftBps);
    event PoolActiveUpdated(bytes32 indexed poolId, bool active);
    event OmnibusFunded6909(address indexed currency, uint256 amount);
    event OmnibusWithdrawn6909(address indexed currency, address indexed to, uint256 amount);
    event PhantomTeleported(bytes32 indexed poolId, uint160 newSqrtPriceX96);

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert Unauthorized();
        _;
    }

    modifier onlyOwnerOrKeeper() {
        if (msg.sender != OWNER && msg.sender != keeper) revert Unauthorized();
        _;
    }

    modifier onlyPoolManager() {
        if (msg.sender != POOL_MANAGER) revert Unauthorized();
        _;
    }

    constructor(address _poolManager, address _owner, address _keeper) {
        if (_poolManager == address(0) || _owner == address(0) || _keeper == address(0) || _owner == _keeper) {
            revert InvalidConfig();
        }
        POOL_MANAGER = _poolManager;
        OWNER = _owner;
        keeper = _keeper;
    }

    receive() external payable {}

    function computePoolId(PoolKey memory key) public pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    function setKeeper(address _newKeeper) external onlyOwner {
        if (_newKeeper == address(0) || _newKeeper == OWNER) revert InvalidConfig();
        keeper = _newKeeper;
    }

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
    }

    /// @notice Sovereign per-pool circuit breaker (disable any individual pair without pausing others!).
    function setPoolActive(bytes32 pid, bool _active) external onlyOwner {
        if (poolConfigs[pid].v3Anchor == address(0)) revert InvalidConfig();
        poolConfigs[pid].active = _active;
        emit PoolActiveUpdated(pid, _active);
    }

    /// @notice Deposit native ETH (`currency == address(0)`) or ERC-20 into shared PoolManager ERC-6909 Omnibus Claims!
    function depositOmnibus(address currency, uint256 amount) external payable onlyOwner {
        uint256 amt = currency == address(0) ? msg.value : amount;
        if (amt == 0) revert InvalidConfig();
        if (currency != address(0)) {
            _safeTransferFrom(currency, msg.sender, address(this), amt);
        }
        _runUnlock(abi.encode(ACT_DEPOSIT_6909, currency, amt, address(0), PoolKey(address(0), address(0), 0, 0, address(0)), int24(0), int24(0), uint128(0), uint160(0)));
        emit OmnibusFunded6909(currency, amt);
    }

    /// @notice Cold-Owner ONLY withdrawal of ERC-6909 omnibus claims back to cold storage (HOT_KEEPER has ZERO access!).
    function withdrawOmnibus(address currency, uint256 amount, address payable recipient) external onlyOwner {
        if (amount == 0 || recipient == address(0)) revert InvalidConfig();
        _runUnlock(abi.encode(ACT_WITHDRAW_6909, currency, amount, address(recipient), PoolKey(address(0), address(0), 0, 0, address(0)), int24(0), int24(0), uint128(0), uint160(0)));
        emit OmnibusWithdrawn6909(currency, recipient, amount);
    }

    /// @notice Register, bind mandatory on-chain V3 anchor, initialize, and plant `L=1,000` liveness dust floor!
    function registerAndSeedPool(
        PoolKey calldata key,
        uint160 initSqrtPriceX96,
        address v3Anchor,
        bool v3Invert,
        int24 halfWidthTicks,
        uint24 baseFeePips,
        uint24 maxFeePips,
        uint16 haircutBps,
        uint16 maxDriftBps,
        uint128 dustLiq
    ) external onlyOwner returns (bytes32 pid) {
        if (
            key.hooks != address(this) || key.fee != DYNAMIC_FEE_FLAG || v3Anchor == address(0)
                || halfWidthTicks <= 0 || dustLiq == 0 || maxDriftBps < 10 || maxDriftBps > 500
                || haircutBps == 0 || haircutBps > 9990 || maxFeePips > 50_000 || baseFeePips > maxFeePips
        ) {
            revert InvalidConfig();
        }
        // Verify V3 anchor is live & readable before registering pool!
        uint160 anchorSp = _readV3SqrtP(v3Anchor, v3Invert);
        if (anchorSp == 0) revert AnchorUnavailable();

        pid = computePoolId(key);
        int24 initTick = IPoolManagerPhantom(POOL_MANAGER).initialize(key, initSqrtPriceX96);
        int24 minTick = (-887272 / key.tickSpacing) * key.tickSpacing;
        int24 maxTick = (887272 / key.tickSpacing) * key.tickSpacing;
        int24 lo = minTick;
        int24 hi = maxTick;
        if (omnibusBalance(key.currency1) == 0) {
            int24 fl = _floorTick(initTick, key.tickSpacing);
            lo = (_getSqrtRatioAtTick(fl) == initSqrtPriceX96) ? fl : (fl + key.tickSpacing);
        } else if (omnibusBalance(key.currency0) == 0) {
            int24 fl = _floorTick(initTick, key.tickSpacing);
            hi = fl;
        }

        poolConfigs[pid] = PhantomPoolConfig({
            active: true,
            v3Invert: v3Invert,
            v3Anchor: v3Anchor,
            halfWidthTicks: halfWidthTicks,
            baseFeePips: baseFeePips,
            maxFeePips: maxFeePips,
            haircutBps: haircutBps,
            maxDriftBps: maxDriftBps,
            dustLiq: dustLiq,
            dustLo: lo,
            dustHi: hi
        });
        oracleSqrtPriceX96[pid] = anchorSp;

        _runUnlock(abi.encode(ACT_SEED_DUST, address(0), uint256(0), address(0), key, lo, hi, dustLiq, uint160(0)));
        emit PoolRegistered(pid, key.currency0, key.currency1, v3Anchor, maxDriftBps);
    }

    /// @notice Keeper updates fair oracle price AND optionally teleports `slot0` across L==0 (bounded strictly vs V3 anchor!).
    function updateOracleAndTeleport(PoolKey calldata key, uint160 fairSqrtP, bool doTeleport) external onlyOwnerOrKeeper {
        bytes32 pid = computePoolId(key);
        PhantomPoolConfig storage cfg = poolConfigs[pid];
        if (!cfg.active || fairSqrtP == 0) revert InvalidConfig();
        uint160 anchorSp = _readV3SqrtP(cfg.v3Anchor, cfg.v3Invert);
        if (anchorSp == 0) revert AnchorUnavailable();
        if (_driftBps(fairSqrtP, anchorSp) > uint256(cfg.maxDriftBps)) {
            revert Slot0AnchorDriftExceeded(fairSqrtP, anchorSp);
        }
        oracleSqrtPriceX96[pid] = fairSqrtP;
        if (doTeleport) {
            _runUnlock(abi.encode(ACT_TELEPORT_SLOT0, address(0), uint256(0), address(0), key, cfg.dustLo, cfg.dustHi, cfg.dustLiq, fairSqrtP));
            emit PhantomTeleported(pid, fairSqrtP);
        }
    }

    function omnibusBalance(address currency) public view returns (uint256) {
        return IPoolManagerPhantom(POOL_MANAGER).balanceOf(address(this), uint256(uint160(currency)));
    }

    function readPoolSlot0(bytes32 poolId) public view returns (uint160 sqrtPriceX96, int24 tick) {
        bytes32 stateSlot = keccak256(abi.encodePacked(poolId, POOLS_SLOT));
        bytes32 word = IPoolManagerPhantom(POOL_MANAGER).extsload(stateSlot);
        assembly ("memory-safe") {
            sqrtPriceX96 := and(word, 0xffffffffffffffffffffffffffffffffffffffff)
            tick := signextend(2, and(shr(160, word), 0xffffff))
        }
    }

    function readV3AnchorSqrtP(bytes32 poolId) public view returns (uint160) {
        PhantomPoolConfig storage cfg = poolConfigs[poolId];
        if (cfg.v3Anchor == address(0)) return 0;
        return _readV3SqrtP(cfg.v3Anchor, cfg.v3Invert);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  UNISWAP v4 HOOK CALLBACKS — EXPLOIT-PROOF V3-ANCHORED ERC-6909 JIT
    // ═══════════════════════════════════════════════════════════════════════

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

    /// @notice V3-ANCHORED JUST-IN-TIME ERC-6909 MATERIALIZATION WITH 4-LAYER ANTI-DRAG DEFENSE!
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int256, uint24)
    {
        // Internal zero-cost teleport swap skips JIT materialization & post-swap check!
        if (sender == address(this)) {
            return (this.beforeSwap.selector, 0, uint24(10) | OVERRIDE_FEE_FLAG);
        }
        if (paused) revert Paused();

        bytes32 pid = computePoolId(key);
        PhantomPoolConfig memory cfg = poolConfigs[pid];
        if (!cfg.active) revert PoolInactive();

        // ── DEFENSE LAYER 2: MANDATORY LIVE ON-CHAIN V3 ANCHOR + PRE-SWAP DRIFT CIRCUIT BREAKER ──
        (uint160 curSqrtP, int24 curTick) = readPoolSlot0(pid);
        uint160 anchorSp = _readV3SqrtP(cfg.v3Anchor, cfg.v3Invert);
        if (anchorSp == 0 || curSqrtP == 0) revert AnchorUnavailable();

        uint160 refSp = anchorSp;
        uint160 oraSp = oracleSqrtPriceX96[pid];
        if (oraSp > 0) {
            // Take the stricter adversarial reference price between on-chain V3 anchor and keeper oracle!
            if (!params.zeroForOne && oraSp > refSp) refSp = oraSp;
            if (params.zeroForOne && oraSp < refSp) refSp = oraSp;
        }

        uint256 preDrift = _driftBps(curSqrtP, anchorSp);
        // Reject unconditionally if slot0 drifted > 2x maxDriftBps OR > maxDriftBps on the adverse trade direction!
        bool adversePre = (!params.zeroForOne && anchorSp > curSqrtP) || (params.zeroForOne && curSqrtP > anchorSp);
        if (preDrift > uint256(cfg.maxDriftBps) * 2 || (adversePre && preDrift > uint256(cfg.maxDriftBps))) {
            revert Slot0AnchorDriftExceeded(curSqrtP, anchorSp);
        }

        uint256 bal0 = omnibusBalance(key.currency0);
        uint256 bal1 = omnibusBalance(key.currency1);

        int24 lo = _floorTick(curTick, key.tickSpacing);
        int24 hi = lo + key.tickSpacing;
        int24 matLo;
        int24 matHi;
        uint128 jitL;
        if (params.zeroForOne) {
            // Taker sells currency0 -> needs our currency1 (below curSqrtP)!
            matLo = lo - cfg.halfWidthTicks;
            matHi = hi;
            uint160 sa = _getSqrtRatioAtTick(matLo);
            uint160 sb = _getSqrtRatioAtTick(matHi);
            if (bal1 > 0 && curSqrtP > sa) {
                uint256 lFrom1 = MizanDynamicMath.mulDivSafe(bal1, Q96, uint256(curSqrtP) - uint256(sa));
                uint256 lCap = lFrom1;
                if (sb > curSqrtP) {
                    if (bal0 == 0) {
                        matHi = lo;
                        uint160 sbPure = _getSqrtRatioAtTick(matHi);
                        lCap = sbPure > sa ? MizanDynamicMath.mulDivSafe(bal1, Q96, uint256(sbPure) - uint256(sa)) : 0;
                    } else {
                        uint256 inter = MizanDynamicMath.mulDivSafe(uint256(curSqrtP), uint256(sb), Q96);
                        uint256 lFrom0 = MizanDynamicMath.mulDivSafe(bal0, inter, uint256(sb) - uint256(curSqrtP));
                        if (lFrom0 < lCap) lCap = lFrom0;
                    }
                }
                jitL = uint128((lCap * uint256(cfg.haircutBps)) / 10_000);
            }
        } else {
            // Taker sells currency1 -> needs our currency0 (above curSqrtP)!
            matLo = lo;
            matHi = hi + cfg.halfWidthTicks;
            uint160 sa = _getSqrtRatioAtTick(matLo);
            uint160 sb = _getSqrtRatioAtTick(matHi);
            if (bal0 > 0 && sb > curSqrtP) {
                uint256 inter = MizanDynamicMath.mulDivSafe(uint256(curSqrtP), uint256(sb), Q96);
                uint256 lFrom0 = MizanDynamicMath.mulDivSafe(bal0, inter, uint256(sb) - uint256(curSqrtP));
                uint256 lCap = lFrom0;
                if (curSqrtP > sa) {
                    if (bal1 == 0) {
                        matLo = hi;
                        uint160 saPure = _getSqrtRatioAtTick(matLo);
                        uint256 interP = MizanDynamicMath.mulDivSafe(uint256(saPure), uint256(sb), Q96);
                        lCap = sb > saPure ? MizanDynamicMath.mulDivSafe(bal0, interP, uint256(sb) - uint256(saPure)) : 0;
                    } else {
                        uint256 lFrom1 = MizanDynamicMath.mulDivSafe(bal1, Q96, uint256(curSqrtP) - uint256(sa));
                        if (lFrom1 < lCap) lCap = lFrom1;
                    }
                }
                jitL = uint128((lCap * uint256(cfg.haircutBps)) / 10_000);
            }
        }

        // ── DEFENSE LAYER 1: NEVER ALLOW SWAP ACROSS EMPTY SIDE (KILLS $0.001 DUST-FLOOR DRAG!) ──
        if (jitL == 0) revert InsufficientOmnibusSide();

        // Materialize shared ERC-6909 omnibus into PoolManager (0 ERC-20 transfers, 0 net hook delta!)
        (int256 callerDelta, ) = IPoolManagerPhantom(POOL_MANAGER).modifyLiquidity(
            key, ModifyLiquidityParams(matLo, matHi, int256(uint256(jitL)), JIT_SALT), ""
        );
        _settleHookDeltaVia6909(key.currency0, int256(int128(callerDelta >> 128)));
        _settleHookDeltaVia6909(key.currency1, int256(int128(callerDelta)));

        // Handoff JIT bounds + V3 anchor to afterSwap via EIP-1153 TSTORE (100 gas!)
        uint256 maxDrift = uint256(cfg.maxDriftBps);
        assembly ("memory-safe") {
            tstore(TSLOT_JIT_ACTIVE, 1)
            tstore(TSLOT_JIT_LO, matLo)
            tstore(TSLOT_JIT_HI, matHi)
            tstore(TSLOT_JIT_LIQ, jitL)
            tstore(TSLOT_ANCHOR_SP, anchorSp)
            tstore(TSLOT_MAX_DRIFT_BPS, maxDrift)
        }

        // ── DEFENSE LAYER 4: 105% DIRECTIONAL V3-ANCHOR + ORACLE LVR-SHIELDED DYNAMIC FEE ──
        uint24 feePips = cfg.baseFeePips;
        if (!params.zeroForOne && refSp > curSqrtP) {
            uint256 gapPips = MizanDynamicMath.mulDivSafe(uint256(refSp - curSqrtP) * 2_100_000, 1, uint256(curSqrtP));
            uint256 tot = uint256(feePips) + gapPips;
            feePips = uint24(tot > cfg.maxFeePips ? cfg.maxFeePips : tot);
        } else if (params.zeroForOne && curSqrtP > refSp) {
            uint256 gapPips = MizanDynamicMath.mulDivSafe(uint256(curSqrtP - refSp) * 2_100_000, 1, uint256(curSqrtP));
            uint256 tot = uint256(feePips) + gapPips;
            feePips = uint24(tot > cfg.maxFeePips ? cfg.maxFeePips : tot);
        }

        return (this.beforeSwap.selector, 0, feePips | OVERRIDE_FEE_FLAG);
    }

    /// @notice RECLAIMS MATERIALIZED LIQUIDITY + FEES AND ENFORCES POST-SWAP ANTI-DRAG CIRCUIT BREAKER!
    function afterSwap(address sender, PoolKey calldata key, SwapParams calldata, int256, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        if (sender == address(this)) return (this.afterSwap.selector, 0);

        uint256 active;
        int24 matLo;
        int24 matHi;
        uint128 jitL;
        uint160 anchorSp;
        uint256 maxDriftBps;
        assembly ("memory-safe") {
            active := tload(TSLOT_JIT_ACTIVE)
            matLo := signextend(2, tload(TSLOT_JIT_LO))
            matHi := signextend(2, tload(TSLOT_JIT_HI))
            jitL := tload(TSLOT_JIT_LIQ)
            anchorSp := tload(TSLOT_ANCHOR_SP)
            maxDriftBps := tload(TSLOT_MAX_DRIFT_BPS)
            tstore(TSLOT_JIT_ACTIVE, 0)
        }

        if (active == 1 && jitL > 0) {
            (int256 callerDelta, ) = IPoolManagerPhantom(POOL_MANAGER).modifyLiquidity(
                key, ModifyLiquidityParams(matLo, matHi, -int256(uint256(jitL)), JIT_SALT), ""
            );
            _settleHookDeltaVia6909(key.currency0, int256(int128(callerDelta >> 128)));
            _settleHookDeltaVia6909(key.currency1, int256(int128(callerDelta)));

            // ── DEFENSE LAYER 3: POST-SWAP ANTI-DRAG INVARIANT! ──
            // Reverts Swap #1 itself if swap overshot jitL and dragged slot0 across dust floor past maxDriftBps!
            (uint160 postSqrtP, ) = readPoolSlot0(computePoolId(key));
            if (_driftBps(postSqrtP, anchorSp) > maxDriftBps) {
                revert Slot0AnchorDriftExceeded(postSqrtP, anchorSp);
            }
        }
        return (this.afterSwap.selector, 0);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  INTERNAL UNLOCK, SAFE ERC-20 & V3 ANCHOR HELPERS
    // ═══════════════════════════════════════════════════════════════════════

    function _readV3SqrtP(address v3Anchor, bool invert) internal view returns (uint160) {
        (bool ok, bytes memory raw) = v3Anchor.staticcall(abi.encodeWithSelector(IV3AnchorPhantom.slot0.selector));
        if (!ok || raw.length < 32) return 0;
        uint160 sp;
        assembly ("memory-safe") {
            sp := mload(add(raw, 32))
        }
        if (sp == 0) return 0;
        if (!invert) return sp;
        uint256 inv = (uint256(1) << 192) / uint256(sp);
        return inv > type(uint160).max ? 0 : uint160(inv);
    }

    /// @dev Fractional price drift in bps: P = sp^2 => |P1 - P2| / P2 ~= 2 * |sp1 - sp2| / sp2 * 10_000.
    function _driftBps(uint160 spA, uint160 spB) internal pure returns (uint256) {
        if (spB == 0) return type(uint256).max;
        uint256 diff = spA > spB ? uint256(spA - spB) : uint256(spB - spA);
        return MizanDynamicMath.mulDivSafe(diff, 20_000, uint256(spB));
    }

    function _runUnlock(bytes memory payload) internal {
        assembly ("memory-safe") { tstore(TSLOT_INTERNAL_UNLOCK, 1) }
        IPoolManagerPhantom(POOL_MANAGER).unlock(payload);
        assembly ("memory-safe") { tstore(TSLOT_INTERNAL_UNLOCK, 0) }
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        uint256 ok;
        assembly ("memory-safe") { ok := tload(TSLOT_INTERNAL_UNLOCK) }
        if (ok != 1) revert Unauthorized();

        (
            uint8 act,
            address currency,
            uint256 amount,
            address recipient,
            PoolKey memory key,
            int24 lo,
            int24 hi,
            uint128 dustL,
            uint160 targetSp
        ) = abi.decode(data, (uint8, address, uint256, address, PoolKey, int24, int24, uint128, uint160));

        if (act == ACT_DEPOSIT_6909) {
            if (currency == address(0)) {
                IPoolManagerPhantom(POOL_MANAGER).settle{value: amount}();
            } else {
                IPoolManagerPhantom(POOL_MANAGER).sync(currency);
                _safeTransfer(currency, POOL_MANAGER, amount);
                IPoolManagerPhantom(POOL_MANAGER).settle();
            }
            IPoolManagerPhantom(POOL_MANAGER).mint(address(this), uint256(uint160(currency)), amount);
        } else if (act == ACT_WITHDRAW_6909) {
            IPoolManagerPhantom(POOL_MANAGER).burn(address(this), uint256(uint160(currency)), amount);
            IPoolManagerPhantom(POOL_MANAGER).take(currency, recipient, amount);
        } else if (act == ACT_SEED_DUST) {
            (int256 d, ) = IPoolManagerPhantom(POOL_MANAGER).modifyLiquidity(
                key, ModifyLiquidityParams(lo, hi, int256(uint256(dustL)), DUST_SALT), ""
            );
            _settleHookDeltaVia6909(key.currency0, int256(int128(d >> 128)));
            _settleHookDeltaVia6909(key.currency1, int256(int128(d)));
        } else if (act == ACT_TELEPORT_SLOT0) {
            int256 net0;
            int256 net1;
            if (dustL > 0) {
                (int256 d, ) = IPoolManagerPhantom(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(lo, hi, -int256(uint256(dustL)), DUST_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            bytes32 pid = computePoolId(key);
            (uint160 curSp, ) = readPoolSlot0(pid);
            if (targetSp != curSp) {
                int256 sd = IPoolManagerPhantom(POOL_MANAGER).swap(
                    key, SwapParams(targetSp < curSp, -1, targetSp), ""
                );
                net0 += int256(int128(sd >> 128));
                net1 += int256(int128(sd));
            }
            if (dustL > 0) {
                (int256 d, ) = IPoolManagerPhantom(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(lo, hi, int256(uint256(dustL)), DUST_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            _settleHookDeltaVia6909(key.currency0, net0);
            _settleHookDeltaVia6909(key.currency1, net1);
        }
        return "";
    }

    function _safeTransfer(address token, address to, uint256 amt) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amt));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amt) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, amt));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _settleHookDeltaVia6909(address currency, int256 delta) internal {
        if (delta < 0) {
            IPoolManagerPhantom(POOL_MANAGER).burn(address(this), uint256(uint160(currency)), uint256(-delta));
        } else if (delta > 0) {
            IPoolManagerPhantom(POOL_MANAGER).mint(address(this), uint256(uint160(currency)), uint256(delta));
        }
    }

    function _floorTick(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 q = tick / spacing;
        if (tick < 0 && (tick % spacing) != 0) q -= 1;
        return q * spacing;
    }

    function _getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            uint256 ratio = (absTick & 0x1) != 0
                ? 0xfffcb933bd6fad37aa2d162d1a594001
                : 0x100000000000000000000000000000000;
            if ((absTick & 0x2) != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if ((absTick & 0x4) != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if ((absTick & 0x8) != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if ((absTick & 0x10) != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if ((absTick & 0x20) != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if ((absTick & 0x40) != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if ((absTick & 0x80) != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if ((absTick & 0x100) != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if ((absTick & 0x200) != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if ((absTick & 0x400) != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if ((absTick & 0x800) != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if ((absTick & 0x1000) != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if ((absTick & 0x2000) != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if ((absTick & 0x4000) != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if ((absTick & 0x8000) != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if ((absTick & 0x10000) != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if ((absTick & 0x20000) != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if ((absTick & 0x40000) != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if ((absTick & 0x80000) != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
            if (tick > 0) ratio = type(uint256).max / ratio;
            sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }
}
