// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanSlotMath} from "./libs/MizanSlotMath.sol";

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

type BeforeSwapDelta is int256;

library BeforeSwapDeltaLibrary {
    function toBeforeSwapDelta(int128 deltaSpecified, int128 deltaUnspecified)
        internal
        pure
        returns (BeforeSwapDelta delta)
    {
        assembly ("memory-safe") {
            delta := or(shl(128, deltaSpecified), and(deltaUnspecified, 0xffffffffffffffffffffffffffffffff))
        }
    }
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function mint(address to, uint256 id, uint256 amount) external;
    function burn(address from, uint256 id, uint256 amount) external;
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
}

interface IERC20Minimal {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title MizanV2Hook
/// @notice Production Uniswap v4 Custom-Accounting (`beforeSwapReturnDelta`) Hook for Project MIZAN v2.2.
/// @dev Ultra-compact Cancun EVM storage + real ERC-6909 PoolManager settlement + on-chain Directed Tier-1 Kalman:
///   - **Slot 0 (`slot0Cov`, bytes32)**: Zero-sqrt unit-Cholesky 5x5 covariance (unrolled Q32 SAR Yul).
///   - **Slot 1 (`slot1State`, uint256)**: Unified hot slot packing Hawkes + rebate + block lock +
///     ALL FIVE 11-bit cross-transaction same-block SLAC counters (211 bits total).
///   - **Slot 2 (`slot2Anchors`, uint256)**: Once-per-block raw price anchors (`4 x uint64` at 1e8 USD precision)
///     driving Directed Tier-1 Anchor-Masked Kalman on Tx #1 (0 touch on Tx #2..#N!).
///   - **Slot 3 (`slot3BlockCache`, uint256)**: Block-scoped cross-tx Kalman-adjusted price cache
///     (`cachedBlock(32b) | 4 x px1e8(56b each = 224b)`). Written ONCE per block on Tx #1,
///     **100% READ-ONLY** on Tx #2..#N on BOTH HyperEVM and Unichain!
///   - **Slot 4 (`slotBal`, uint256)**: All 5 authenticated internal spot balances (`5 x uint51`) backed 1:1
///     by Uniswap v4 PoolManager ERC-6909 claim tokens (`depositSpot` / `withdrawSpot` + `mint` / `burn`).
///   - **EIP-1153 Transient Storage (`TLOAD`/`TSTORE`)**: Strictly transaction-scoped intra-tx multi-hop cache.
contract MizanV2Hook {
    using MizanSlotMath for bytes32;
    using MizanSlotMath for uint256;

    uint160 public constant BEFORE_SWAP_FLAG = 1 << 7;               // 0x0080
    uint160 public constant BEFORE_SWAP_RETURNS_DELTA_FLAG = 1 << 3; // 0x0008
    uint160 public constant REQUIRED_HOOK_FLAGS = BEFORE_SWAP_FLAG | BEFORE_SWAP_RETURNS_DELTA_FLAG; // 0x0088
    uint160 public constant ALL_HOOK_MASK = (1 << 14) - 1;
    bytes4 public constant BEFORE_SWAP_SELECTOR = 0x575e24b4;

    uint8 internal constant ACTION_DEPOSIT = 1;
    uint8 internal constant ACTION_WITHDRAW = 2;

    address public immutable POOL_MANAGER;
    address public immutable OWNER;
    address public immutable HYPERCORE_PRECOMPILE;
    address public immutable ORACLE_SIGNER;
    bool public immutable IS_UNICHAIN_TEE;
    uint8 public immutable TIER1_DONOR_MASK;

    address public immutable ASSET_0;
    address public immutable ASSET_1;
    address public immutable ASSET_2;
    address public immutable ASSET_3;
    address public immutable ASSET_4;

    uint64 internal immutable SCALE_0;
    uint64 internal immutable SCALE_1;
    uint64 internal immutable SCALE_2;
    uint64 internal immutable SCALE_3;
    uint64 internal immutable SCALE_4;

    uint64 internal immutable BAL_UNIT_0;
    uint64 internal immutable BAL_UNIT_1;
    uint64 internal immutable BAL_UNIT_2;
    uint64 internal immutable BAL_UNIT_3;
    uint64 internal immutable BAL_UNIT_4;

    uint64 internal immutable BAL_TO_WAD_0;
    uint64 internal immutable BAL_TO_WAD_1;
    uint64 internal immutable BAL_TO_WAD_2;
    uint64 internal immutable BAL_TO_WAD_3;
    uint64 internal immutable BAL_TO_WAD_4;

    uint64 internal immutable PX_SCALE_1;
    uint64 internal immutable PX_SCALE_2;
    uint64 internal immutable PX_SCALE_3;
    uint64 internal immutable PX_SCALE_4;

    uint32 internal immutable SPOT_ID_1;
    uint32 internal immutable SPOT_ID_2;
    uint32 internal immutable SPOT_ID_3;
    uint32 internal immutable SPOT_ID_4;

    uint16 internal immutable W_0;
    uint16 internal immutable W_1;
    uint16 internal immutable W_2;
    uint16 internal immutable W_3;
    uint16 internal immutable W_4;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant PX_1E8_TO_WAD = 1e10;
    uint256 internal constant BPS = 1e4;
    uint256 internal constant MASK51 = (1 << 51) - 1;
    uint256 internal constant MASK56 = (1 << 56) - 1;
    uint256 internal constant MAX_SWAP_NATIVE = 1e30; // Safely < int128.max; prevents unchecked WAD mul overflow
    uint256 public constant HYPERCORE_PRECOMPILE_GAS_CAP = 10_000; // Normal spotPx(uint32)=6,160 gas; caps invalid-ID burn
    uint256 public constant HYPERCORE_BBO_GAS_CAP = 12_000;        // Normal bbo(uint32)=8,240 gas; caps invalid-ID burn
    address public constant HYPERCORE_BBO_PRECOMPILE = 0x000000000000000000000000000000000000080e;
    uint256 public constant MAX_ORACLE_STALE_BLOCKS = 25;          // ~5s on Unichain 200ms Flashblocks
    uint256 internal constant SECP256K1_HALF_N =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    uint256 internal constant HUB_SINGLE_CAP_PERMILLE = 330;
    uint256 internal constant HUB_BLOCK_CAP_PERMILLE = 990;
    uint256 internal constant PERIPH_BLOCK_CAP_PERMILLE = 900;
    // Live-mainnet-calibrated spread floors (strictly above live HyperEVM 1.95 bps p95 0x808 lag,
    // while still comfortably beating Unichain 5 bps pools on retail flow!)
    uint256 public constant LIVE_BASE_SPREAD_BPS_E2 = 300;   // 3.00 bps
    uint256 public constant LIVE_FLOOR_SPREAD_BPS_E2 = 220;  // 2.20 bps
    uint256 internal constant MIN_SPREAD_FLOOR_BPS = 200;    // 2.00 bps hard floor after rebates

    uint256 internal constant TSLOT_INTRA_TX_PX_FLAG =
        0x7f6c9a2e4d18b3c0a5e91f28d4b7c6018e2a3f5091d4c2b8a7e6f01234567810;
    uint256 internal constant TSLOT_INTRA_TX_PX_PACKED =
        0x7f6c9a2e4d18b3c0a5e91f28d4b7c6018e2a3f5091d4c2b8a7e6f01234567811;
    uint256 internal constant TSLOT_INTRA_TX_JUMP_RET =
        0x7f6c9a2e4d18b3c0a5e91f28d4b7c6018e2a3f5091d4c2b8a7e6f01234567812;

    bytes32 public slot0Cov;
    uint256 public slot1State;      // Hawkes + rebate + block lock + 5x11b cross-tx SLAC
    uint256 public slot2Anchors;    // Once-per-block raw price anchors (4 x uint64 at 1e8 USD)
    uint256 public slot3BlockCache; // Block-scoped Kalman-adjusted price cache (32b block | 4 x 56b px1e8)
    uint256 public slotBal;         // All 5 authenticated internal spot balances (5 x uint51)

    error Unauthorized();
    error InvalidHookAddressFlags(uint160 actualFlags, uint160 requiredFlags);
    error ExactOutputDisabledOnCanary();
    error UnknownPoolToken();
    error PrecompileEmptyReturn();
    error PrecompileZeroPrice();
    error PrecompilePriceOverflow();
    error InvalidHookData();
    error InvalidOracleSignature();
    error ExpiredOracleQuote();
    error StaleOraclePrice();
    error InsufficientSpotBalance();
    error SameBlockSlacCapExceeded();
    error ZeroAmount();
    error InvalidDecimals();
    error BalanceOverflow();
    error TransferFailed();

    event CovarianceUpdated(bytes32 indexed newSlot0);
    event SpotDeposited(uint8 indexed assetIdx, uint256 amountNative);
    event SpotWithdrawn(uint8 indexed assetIdx, uint256 amountNative, address indexed recipient);

    constructor(
        address _poolManager,
        address _owner,
        address _hyperCorePrecompile,
        address _oracleSigner,
        bool _isUnichainTee,
        uint8 _tier1DonorMask,
        address[5] memory _assets,
        uint8[5] memory _tokenDecimals,
        uint8[5] memory _hyperCoreSzDecimals,
        uint32[5] memory _hyperCoreSpotIds,
        uint16[5] memory _targetWeightsBps,
        bytes32 _initSlot0Cov,
        uint256 _initSlot1State,
        uint256 _initSlot2Anchors,
        bool _enforceHookAddressBits
    ) {
        if (_enforceHookAddressBits) {
            uint160 flags = uint160(address(this)) & ALL_HOOK_MASK;
            if (flags != REQUIRED_HOOK_FLAGS) revert InvalidHookAddressFlags(flags, REQUIRED_HOOK_FLAGS);
        }
        if (_hyperCorePrecompile == address(0) && _oracleSigner == address(0)) {
            revert InvalidOracleSignature();
        }
        uint64[5] memory sc;
        uint64[5] memory bu;
        for (uint256 k = 0; k < 5; ++k) {
            if (_tokenDecimals[k] > 18 || _hyperCoreSzDecimals[k] > 8) revert InvalidDecimals();
            sc[k] = uint64(10 ** uint256(18 - _tokenDecimals[k]));
            bu[k] = _tokenDecimals[k] > 9 ? uint64(10 ** uint256(_tokenDecimals[k] - 9)) : 1;
        }
        POOL_MANAGER = _poolManager;
        OWNER = _owner;
        HYPERCORE_PRECOMPILE = _hyperCorePrecompile;
        ORACLE_SIGNER = _oracleSigner;
        IS_UNICHAIN_TEE = _isUnichainTee;
        TIER1_DONOR_MASK = _tier1DonorMask;
        ASSET_0 = _assets[0]; ASSET_1 = _assets[1]; ASSET_2 = _assets[2]; ASSET_3 = _assets[3]; ASSET_4 = _assets[4];
        SCALE_0 = sc[0]; SCALE_1 = sc[1]; SCALE_2 = sc[2]; SCALE_3 = sc[3]; SCALE_4 = sc[4];
        BAL_UNIT_0 = bu[0]; BAL_UNIT_1 = bu[1]; BAL_UNIT_2 = bu[2]; BAL_UNIT_3 = bu[3]; BAL_UNIT_4 = bu[4];
        BAL_TO_WAD_0 = bu[0] * sc[0]; BAL_TO_WAD_1 = bu[1] * sc[1]; BAL_TO_WAD_2 = bu[2] * sc[2];
        BAL_TO_WAD_3 = bu[3] * sc[3]; BAL_TO_WAD_4 = bu[4] * sc[4];
        PX_SCALE_1 = uint64(10 ** uint256(10 + _hyperCoreSzDecimals[1]));
        PX_SCALE_2 = uint64(10 ** uint256(10 + _hyperCoreSzDecimals[2]));
        PX_SCALE_3 = uint64(10 ** uint256(10 + _hyperCoreSzDecimals[3]));
        PX_SCALE_4 = uint64(10 ** uint256(10 + _hyperCoreSzDecimals[4]));
        SPOT_ID_1 = _hyperCoreSpotIds[1]; SPOT_ID_2 = _hyperCoreSpotIds[2];
        SPOT_ID_3 = _hyperCoreSpotIds[3]; SPOT_ID_4 = _hyperCoreSpotIds[4];
        W_0 = _targetWeightsBps[0]; W_1 = _targetWeightsBps[1]; W_2 = _targetWeightsBps[2];
        W_3 = _targetWeightsBps[3]; W_4 = _targetWeightsBps[4];
        slot0Cov = _initSlot0Cov;
        slot1State = _initSlot1State;
        slot2Anchors = _initSlot2Anchors;
    }

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert Unauthorized();
        _;
    }

    modifier onlyPoolManager() {
        if (msg.sender != POOL_MANAGER) revert Unauthorized();
        _;
    }

    function _asset(uint8 k) internal view returns (address) {
        if (k == 0) return ASSET_0;
        if (k == 1) return ASSET_1;
        if (k == 2) return ASSET_2;
        if (k == 3) return ASSET_3;
        if (k == 4) return ASSET_4;
        revert UnknownPoolToken();
    }

    function _scale(uint8 k) internal view returns (uint256) {
        if (k == 0) return SCALE_0;
        if (k == 1) return SCALE_1;
        if (k == 2) return SCALE_2;
        if (k == 3) return SCALE_3;
        return SCALE_4;
    }

    function _balUnit(uint8 k) internal view returns (uint256) {
        if (k == 0) return BAL_UNIT_0;
        if (k == 1) return BAL_UNIT_1;
        if (k == 2) return BAL_UNIT_2;
        if (k == 3) return BAL_UNIT_3;
        return BAL_UNIT_4;
    }

    function internalBalances(uint256 k) external view returns (uint256) {
        return ((slotBal >> (k * 51)) & MASK51) * _balUnit(uint8(k));
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(
            abi.encodeWithSelector(IERC20Minimal.transferFrom.selector, from, to, amount)
        );
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    /// @notice Deposit real ERC-20 spot capital into PoolManager as ERC-6909 claims backing `slotBal` 1:1.
    function depositSpot(uint8 assetIdx, uint256 amountNative) external onlyOwner {
        if (assetIdx >= 5) revert UnknownPoolToken();
        if (amountNative == 0) revert ZeroAmount();
        IPoolManager(POOL_MANAGER).unlock(abi.encode(ACTION_DEPOSIT, assetIdx, amountNative, msg.sender));
    }

    /// @notice Withdraw real ERC-20 spot capital out of PoolManager back to `recipient`, debiting `slotBal` strictly.
    function withdrawSpot(uint8 assetIdx, uint256 amountNative, address recipient) external onlyOwner {
        if (assetIdx >= 5) revert UnknownPoolToken();
        if (amountNative == 0 || recipient == address(0)) revert ZeroAmount();
        uint256 bu = _balUnit(assetIdx);
        uint256 units = (amountNative + bu - 1) / bu;
        uint256 shift = uint256(assetIdx) * 51;
        uint256 sb = slotBal;
        uint256 cur = (sb >> shift) & MASK51;
        if (units > cur) revert InsufficientSpotBalance();
        slotBal = (sb & ~(MASK51 << shift)) | ((cur - units) << shift);
        IPoolManager(POOL_MANAGER).unlock(abi.encode(ACTION_WITHDRAW, assetIdx, amountNative, recipient));
        emit SpotWithdrawn(assetIdx, amountNative, recipient);
    }

    /// @notice Uniswap v4 `unlockCallback` settling real ERC-20 <-> ERC-6909 spot deposits & withdrawals.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (uint8 action, uint8 assetIdx, uint256 amountNative, address actor) =
            abi.decode(data, (uint8, uint8, uint256, address));
        address token = _asset(assetIdx);
        if (action == ACTION_DEPOSIT) {
            IPoolManager(POOL_MANAGER).sync(token);
            _safeTransferFrom(token, actor, POOL_MANAGER, amountNative);
            uint256 paid = IPoolManager(POOL_MANAGER).settle();
            if (paid == 0) revert ZeroAmount();
            IPoolManager(POOL_MANAGER).mint(address(this), uint256(uint160(token)), paid);
            uint256 units = paid / _balUnit(assetIdx);
            if (units == 0) revert ZeroAmount();
            uint256 shift = uint256(assetIdx) * 51;
            uint256 sb = slotBal;
            uint256 next = ((sb >> shift) & MASK51) + units;
            if (next > MASK51) revert BalanceOverflow();
            slotBal = (sb & ~(MASK51 << shift)) | (next << shift);
            emit SpotDeposited(assetIdx, paid);
        } else if (action == ACTION_WITHDRAW) {
            IPoolManager(POOL_MANAGER).burn(address(this), uint256(uint160(token)), amountNative);
            IPoolManager(POOL_MANAGER).take(token, actor, amountNative);
        } else {
            revert Unauthorized();
        }
        return "";
    }

    function updateCovarianceSlot0(bytes32 newSlot0) external onlyOwner {
        slot0Cov = newSlot0;
        emit CovarianceUpdated(newSlot0);
    }

    /// @notice Push fresh verified oracle prices into once-per-block Kalman + Slot 3 so standard routers
    ///         passing empty `hookData = ""` can swap permissionlessly on Unichain.
    function pushOraclePrices(uint256 p1Wad, uint256 p2Wad, uint256 p3Wad, uint256 p4Wad) external {
        if (msg.sender != ORACLE_SIGNER && msg.sender != OWNER) revert Unauthorized();
        if (p1Wad == 0 || p2Wad == 0 || p3Wad == 0 || p4Wad == 0) revert PrecompileZeroPrice();
        _applyKalmanAndCacheBlock(p1Wad, p2Wad, p3Wad, p4Wad);
    }

    function readHyperCoreRawPx(uint32 spotAssetId) public view returns (uint256 rawPx) {
        address pre = HYPERCORE_PRECOMPILE;
        if (pre == address(0)) revert PrecompileEmptyReturn();
        bool ok;
        uint256 rdSize;
        assembly ("memory-safe") {
            mstore(0x00, spotAssetId)
            // Explicit gas cap (10,000 gas vs 6,160 normal cost) prevents HyperCore invalid-ID all-gas burn.
            ok := staticcall(HYPERCORE_PRECOMPILE_GAS_CAP, pre, 0x00, 0x20, 0x00, 0x20)
            rdSize := returndatasize()
            rawPx := mload(0x00)
        }
        if (!ok || rdSize < 32) revert PrecompileEmptyReturn();
        if (rawPx == 0) revert PrecompileZeroPrice();
    }

    function readHyperCoreSpotPxWad(uint32 spotAssetId, uint8 szDec) public view returns (uint256) {
        if (szDec > 8) revert InvalidDecimals();
        return readHyperCoreRawPx(spotAssetId) * (10 ** uint256(10 + szDec));
    }

    /// @notice Capped read of HyperCore 0x80e live orderbook BBO (`10000 + spotIdx` for spot markets).
    function readHyperCoreBbo(uint32 spotAssetId) public view returns (uint64 bidRaw, uint64 askRaw) {
        uint256 assetQuery = 10_000 + uint256(spotAssetId);
        bool ok;
        uint256 rdSize;
        uint256 b;
        uint256 a;
        assembly ("memory-safe") {
            mstore(0x00, assetQuery)
            ok := staticcall(HYPERCORE_BBO_GAS_CAP, HYPERCORE_BBO_PRECOMPILE, 0x00, 0x20, 0x00, 0x40)
            rdSize := returndatasize()
            b := mload(0x00)
            a := mload(0x20)
        }
        if (!ok || rdSize < 64) revert PrecompileEmptyReturn();
        if (b == 0 || a < b || a > type(uint64).max) revert PrecompileZeroPrice();
        bidRaw = uint64(b);
        askRaw = uint64(a);
    }

    function computeOracleDigest(
        uint256 p1Wad,
        uint256 p2Wad,
        uint256 p3Wad,
        uint256 p4Wad,
        uint256 deadline
    ) public view returns (bytes32) {
        bytes32 inner = keccak256(abi.encode(block.chainid, address(this), p1Wad, p2Wad, p3Wad, p4Wad, deadline));
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
    }

    function _verifySignedHookData(bytes calldata hookData)
        internal
        view
        returns (uint256 p1, uint256 p2, uint256 p3, uint256 p4)
    {
        if (hookData.length != 256) revert InvalidHookData();
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
        assembly ("memory-safe") {
            let off := hookData.offset
            p1 := calldataload(off)
            p2 := calldataload(add(off, 32))
            p3 := calldataload(add(off, 64))
            p4 := calldataload(add(off, 96))
            deadline := calldataload(add(off, 128))
            v := calldataload(add(off, 160))
            r := calldataload(add(off, 192))
            s := calldataload(add(off, 224))
        }
        if (p1 == 0 || p2 == 0 || p3 == 0 || p4 == 0) revert PrecompileZeroPrice();
        if (block.timestamp > deadline) revert ExpiredOracleQuote();
        if ((v != 27 && v != 28) || uint256(s) > SECP256K1_HALF_N) revert InvalidOracleSignature();
        address recovered = ecrecover(computeOracleDigest(p1, p2, p3, p4, deadline), v, r, s);
        if (recovered == address(0) || recovered != ORACLE_SIGNER) revert InvalidOracleSignature();
    }

    function _clampReturnBpsE2(uint256 cur1e8, uint256 prev1e8) internal pure returns (int256 ret) {
        if (prev1e8 == 0) return 0;
        unchecked {
            int256 diff = int256(cur1e8) - int256(prev1e8);
            // Clamp huge jumps before scaling to prevent overflow
            if (diff > int256(prev1e8)) return 10_000;
            if (diff < -int256(prev1e8)) return -10_000;
            ret = (diff * 1_000_000) / int256(prev1e8);
            if (ret > 10_000) ret = 10_000;
            else if (ret < -10_000) ret = -10_000;
        }
    }

    function _packJump01Bps(int256 r1, int256 r2, int256 r3, int256 r4) internal pure returns (uint48 packed) {
        unchecked {
            uint256 q1 = uint256(_clampI11(r1 / 10)) & 0x7ff;
            uint256 q2 = uint256(_clampI11(r2 / 10)) & 0x7ff;
            uint256 q3 = uint256(_clampI11(r3 / 10)) & 0x7ff;
            uint256 q4 = uint256(_clampI11(r4 / 10)) & 0x7ff;
            packed = uint48(q1 | (q2 << 11) | (q3 << 22) | (q4 << 33));
        }
    }

    function _clampI11(int256 x) internal pure returns (int256) {
        if (x > 1023) return 1023;
        if (x < -1023) return -1023;
        return x;
    }

    function _unpackJumpRet01Bps(uint48 jumpBits44, uint8 idx) internal pure returns (int256) {
        if (idx == 0) return 0;
        unchecked {
            uint256 raw = (uint256(jumpBits44) >> (uint256(idx - 1) * 11)) & 0x7ff;
            return raw >= 1024 ? int256(raw) - 2048 : int256(raw);
        }
    }

    function _applyDirectedKalman1e8(
        uint256 c1,
        uint256 c2,
        uint256 c3,
        uint256 c4,
        uint256 prevSlot2,
        bool isFreshBlockDelta
    ) internal view returns (uint256 e1, uint256 e2, uint256 e3, uint256 e4, uint48 jumpBits44) {
        // Real-world HyperEVM 0x808 lag is 0.34 bps median (1.62 bps p95).
        // NEVER extrapolate stale multi-block (>3 blocks) slot2Anchors deltas onto mid-price,
        // or sporadic swaps create self-inflicted +/-6.5 bps LVR!
        // Instead: anchor mid-price tightly to live oracle (e = c) and route fresh (<=3 blk)
        // Directed Tier-1-masked jump innovations strictly into asymmetric spread widening (jumpBits44).
        if (prevSlot2 == 0 || !isFreshBlockDelta) return (c1, c2, c3, c4, 0);
        (uint64 o1, uint64 o2, uint64 o3, uint64 o4) = MizanSlotMath.unpackSlot2Prices1e8(prevSlot2);
        int256 r1 = _clampReturnBpsE2(c1, o1);
        int256 r2 = _clampReturnBpsE2(c2, o2);
        int256 r3 = _clampReturnBpsE2(c3, o3);
        int256 r4 = _clampReturnBpsE2(c4, o4);

        // Directed Tier-1 Anchor-Masked innovation propagation:
        // Thin peripheral books NEVER project jump signal back onto Tier-1 anchors (exact 0 bps spoof leak!),
        // while Tier-1 anchor jumps project outward to shield peripherals asymmetrically!
        uint8 mask = TIER1_DONOR_MASK;
        int256 t1Sum = 0;
        int256 t1Cnt = 0;
        unchecked {
            if ((mask & 0x02) != 0) { t1Sum += r1; ++t1Cnt; }
            if ((mask & 0x04) != 0) { t1Sum += r2; ++t1Cnt; }
            if ((mask & 0x08) != 0) { t1Sum += r3; ++t1Cnt; }
            if ((mask & 0x10) != 0) { t1Sum += r4; ++t1Cnt; }
            int256 t1Avg = t1Cnt > 0 ? (t1Sum / t1Cnt) : int256(0);

            int256 j1 = (mask & 0x02) != 0 ? r1 : ((12 * r1 + 45 * t1Avg) / 100);
            int256 j2 = (mask & 0x04) != 0 ? r2 : ((12 * r2 + 45 * t1Avg) / 100);
            int256 j3 = (mask & 0x08) != 0 ? r3 : ((12 * r3 + 45 * t1Avg) / 100);
            int256 j4 = (mask & 0x10) != 0 ? r4 : ((12 * r4 + 45 * t1Avg) / 100);
            jumpBits44 = _packJump01Bps(j1, j2, j3, j4);
        }
        return (c1, c2, c3, c4, jumpBits44);
    }

    /// @notice Strict once-per-block Directed Tier-1 Anchor-Masked Kalman update + Slot 3 (4x56b) + TSTORE cache.
    function _applyKalmanAndCacheBlock(uint256 p1Wad, uint256 p2Wad, uint256 p3Wad, uint256 p4Wad)
        internal
        returns (uint256 p1, uint256 p2, uint256 p3, uint256 p4)
    {
        uint256 s3 = slot3BlockCache;
        uint32 curBlk = uint32(block.number);
        if (uint32(s3 >> 224) == curBlk) {
            // Strict once-per-block Kalman lock: return already-locked block prices!
            unchecked {
                uint256 pxBits = s3 & ((1 << 224) - 1);
                p1 = (pxBits & MASK56) * PX_1E8_TO_WAD;
                p2 = ((pxBits >> 56) & MASK56) * PX_1E8_TO_WAD;
                p3 = ((pxBits >> 112) & MASK56) * PX_1E8_TO_WAD;
                p4 = ((pxBits >> 168) & MASK56) * PX_1E8_TO_WAD;
                assembly ("memory-safe") {
                    tstore(TSLOT_INTRA_TX_PX_FLAG, 1)
                    tstore(TSLOT_INTRA_TX_PX_PACKED, pxBits)
                }
                return (p1, p2, p3, p4);
            }
        }

        uint256 c1 = p1Wad / PX_1E8_TO_WAD;
        uint256 c2 = p2Wad / PX_1E8_TO_WAD;
        uint256 c3 = p3Wad / PX_1E8_TO_WAD;
        uint256 c4 = p4Wad / PX_1E8_TO_WAD;
        if (c1 == 0 || c2 == 0 || c3 == 0 || c4 == 0) revert PrecompileZeroPrice();
        if ((c1 | c2 | c3 | c4) > MASK56) revert PrecompilePriceOverflow();

        uint32 prevCachedBlk = uint32(s3 >> 224);
        bool isFreshBlockDelta = prevCachedBlk != 0 && curBlk > prevCachedBlk && (curBlk - prevCachedBlk) <= 3;
        (uint256 e1, uint256 e2, uint256 e3, uint256 e4, uint48 jumpBits44) =
            _applyDirectedKalman1e8(c1, c2, c3, c4, slot2Anchors, isFreshBlockDelta);
        if ((e1 | e2 | e3 | e4) > MASK56) revert PrecompilePriceOverflow();

        // Persist raw anchors once per block in Slot 2, locked Kalman-adjusted prices in Slot 3 (4 x 56b),
        // and pass jumpBits44 via TSTORE so Slot 1 stores it with ZERO extra SSTORE!
        slot2Anchors = MizanSlotMath.packSlot2Prices1e8(uint64(c1), uint64(c2), uint64(c3), uint64(c4));
        unchecked {
            uint256 newPxBits = e1 | (e2 << 56) | (e3 << 112) | (e4 << 168);
            slot3BlockCache = (uint256(curBlk) << 224) | newPxBits;
            assembly ("memory-safe") {
                tstore(TSLOT_INTRA_TX_PX_FLAG, 1)
                tstore(TSLOT_INTRA_TX_PX_PACKED, newPxBits)
                tstore(TSLOT_INTRA_TX_JUMP_RET, or(shl(48, 1), jumpBits44))
            }
            p1 = e1 * PX_1E8_TO_WAD;
            p2 = e2 * PX_1E8_TO_WAD;
            p3 = e3 * PX_1E8_TO_WAD;
            p4 = e4 * PX_1E8_TO_WAD;
        }
    }

    /// @notice Unified three-tier price reader for both HyperEVM (0x808) and Unichain (signed hookData / fresh cache):
    ///   - Tier 1 (EIP-1153 TLOAD): intra-tx multi-hop hit (0 SLOAD, 0 staticcall, 0 ecrecover).
    ///   - Tier 2 (Slot 3 read-only SLOAD): same-block cross-tx hit (0 SSTORE, 0 Slot-2 touch, 0 staticcall!).
    ///   - Miss (Tx #1 of new block): reads native 0x808 (10k gas cap) or verified ECDSA hookData, runs
    ///     Directed Tier-1 Kalman once, and caches locked block prices in Slot 3 (4 x 56b) + TSTORE.
    function _getVerifiedPrices(bytes calldata hookData)
        internal
        returns (uint256 p1, uint256 p2, uint256 p3, uint256 p4)
    {
        uint256 tHit;
        uint256 tPacked;
        assembly ("memory-safe") {
            tHit := tload(TSLOT_INTRA_TX_PX_FLAG)
            tPacked := tload(TSLOT_INTRA_TX_PX_PACKED)
        }
        unchecked {
            if (tHit == 1) {
                p1 = (tPacked & MASK56) * PX_1E8_TO_WAD;
                p2 = ((tPacked >> 56) & MASK56) * PX_1E8_TO_WAD;
                p3 = ((tPacked >> 112) & MASK56) * PX_1E8_TO_WAD;
                p4 = ((tPacked >> 168) & MASK56) * PX_1E8_TO_WAD;
                return (p1, p2, p3, p4);
            }
        }

        uint256 s3 = slot3BlockCache;
        uint32 cachedBlk = uint32(s3 >> 224);
        uint32 curBlk = uint32(block.number);

        if (HYPERCORE_PRECOMPILE != address(0)) {
            if (cachedBlk == curBlk) {
                return _serveFromSlot3(s3);
            }
            uint256 r1 = readHyperCoreRawPx(SPOT_ID_1);
            uint256 r2 = readHyperCoreRawPx(SPOT_ID_2);
            uint256 r3 = readHyperCoreRawPx(SPOT_ID_3);
            uint256 r4 = readHyperCoreRawPx(SPOT_ID_4);
            if ((r1 | r2 | r3 | r4) > MASK56) revert PrecompilePriceOverflow();
            return _applyKalmanAndCacheBlock(
                r1 * PX_SCALE_1, r2 * PX_SCALE_2, r3 * PX_SCALE_3, r4 * PX_SCALE_4
            );
        }

        // Unichain trustless path:
        if (hookData.length > 0) {
            (uint256 s1, uint256 s2, uint256 s3p, uint256 s4) = _verifySignedHookData(hookData);
            return _applyKalmanAndCacheBlock(s1, s2, s3p, s4);
        }
        // Empty hookData (standard Uniswap Universal Router / 1inch): read fresh Slot 3 within staleness bound
        if (cachedBlk == 0 || uint256(curBlk) > uint256(cachedBlk) + MAX_ORACLE_STALE_BLOCKS) {
            revert StaleOraclePrice();
        }
        return _serveFromSlot3(s3);
    }

    function _serveFromSlot3(uint256 s3) internal returns (uint256 p1, uint256 p2, uint256 p3, uint256 p4) {
        unchecked {
            uint256 pxBits = s3 & ((1 << 224) - 1);
            p1 = (pxBits & MASK56) * PX_1E8_TO_WAD;
            p2 = ((pxBits >> 56) & MASK56) * PX_1E8_TO_WAD;
            p3 = ((pxBits >> 112) & MASK56) * PX_1E8_TO_WAD;
            p4 = ((pxBits >> 168) & MASK56) * PX_1E8_TO_WAD;
            assembly ("memory-safe") {
                tstore(TSLOT_INTRA_TX_PX_FLAG, 1)
                tstore(TSLOT_INTRA_TX_PX_PACKED, pxBits)
            }
        }
    }

    function _lookupAssetIndex(address token) internal view returns (uint8) {
        if (token == ASSET_0) return 0;
        if (token == ASSET_1) return 1;
        if (token == ASSET_2) return 2;
        if (token == ASSET_3) return 3;
        if (token == ASSET_4) return 4;
        revert UnknownPoolToken();
    }

    function safePriorityFeeMilliGwei() public view returns (uint256) {
        unchecked {
            return tx.gasprice > block.basefee ? (tx.gasprice - block.basefee) / 1e6 : 0;
        }
    }

    function beforeSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    ) external onlyPoolManager returns (bytes4, BeforeSwapDelta, uint24) {
        if (params.amountSpecified >= 0) revert ExactOutputDisabledOnCanary();
        if (params.amountSpecified == type(int256).min) revert BalanceOverflow();

        uint256 amountInNative;
        unchecked { amountInNative = uint256(-params.amountSpecified); }
        if (amountInNative > MAX_SWAP_NATIVE) revert BalanceOverflow();

        address inCurrency = params.zeroForOne ? key.currency0 : key.currency1;
        address outCurrency = params.zeroForOne ? key.currency1 : key.currency0;
        uint8 inIdx = _lookupAssetIndex(inCurrency);
        uint8 outIdx = _lookupAssetIndex(outCurrency);

        (uint256 p1, uint256 p2, uint256 p3, uint256 p4) = _getVerifiedPrices(hookData);

        uint256 amountOutNative = _executeHotSwap(
            inIdx, outIdx, amountInNative, p1, p2, p3, p4, LIVE_BASE_SPREAD_BPS_E2, LIVE_FLOOR_SPREAD_BPS_E2
        );
        if (amountOutNative > MAX_SWAP_NATIVE) revert BalanceOverflow();

        // Real Uniswap v4 ERC-6909 PoolManager settlement:
        // Clears hook's +amountInNative claim (mint) and -amountOutNative debt (burn) cleanly inside unlock()!
        IPoolManager(POOL_MANAGER).mint(address(this), uint256(uint160(inCurrency)), amountInNative);
        IPoolManager(POOL_MANAGER).burn(address(this), uint256(uint160(outCurrency)), amountOutNative);

        BeforeSwapDelta delta = BeforeSwapDeltaLibrary.toBeforeSwapDelta(
            int128(int256(amountInNative)),
            -int128(int256(amountOutNative))
        );
        return (BEFORE_SWAP_SELECTOR, delta, 0);
    }

    function computeAndApplySwap(
        uint8 inIdx,
        uint8 outIdx,
        uint256 amountInNative,
        uint256[5] calldata refPricesWad,
        uint256 baseSpreadBpsE2,
        uint256 floorSpreadBpsE2
    ) external returns (uint256 amountOutNative) {
        if (msg.sender != POOL_MANAGER && msg.sender != OWNER) revert Unauthorized();
        return _executeHotSwap(
            inIdx, outIdx, amountInNative,
            refPricesWad[1], refPricesWad[2], refPricesWad[3], refPricesWad[4],
            baseSpreadBpsE2, floorSpreadBpsE2
        );
    }

    function _executeHotSwap(
        uint8 inIdx,
        uint8 outIdx,
        uint256 amountInNative,
        uint256 p1,
        uint256 p2,
        uint256 p3,
        uint256 p4,
        uint256 baseSpreadBpsE2,
        uint256 floorSpreadBpsE2
    ) internal returns (uint256 amountOutNative) {
        if (amountInNative == 0) revert ZeroAmount();
        if (amountInNative > MAX_SWAP_NATIVE) revert BalanceOverflow();
        if (inIdx == outIdx || inIdx >= 5 || outIdx >= 5) revert UnknownPoolToken();

        uint256 sb = slotBal;
        uint256 outShift = uint256(outIdx) * 51;
        uint256 outBalUnits = (sb >> outShift) & MASK51;
        if (outBalUnits == 0) revert InsufficientSpotBalance();
        uint256 outBalNative;
        unchecked { outBalNative = outBalUnits * _balUnit(outIdx); }

        int256 szIn;
        int256 szOut;
        uint256 pairVarQ32;
        unchecked {
            uint256 v0 = (sb & MASK51) * BAL_TO_WAD_0;
            uint256 v1 = ((((sb >> 51) & MASK51) * BAL_TO_WAD_1) * p1) / WAD;
            uint256 v2 = ((((sb >> 102) & MASK51) * BAL_TO_WAD_2) * p2) / WAD;
            uint256 v3 = ((((sb >> 153) & MASK51) * BAL_TO_WAD_3) * p3) / WAD;
            uint256 v4 = ((((sb >> 204) & MASK51) * BAL_TO_WAD_4) * p4) / WAD;
            uint256 tv = v0 + v1 + v2 + v3 + v4;

            (szIn, szOut, pairVarQ32) = slot0Cov.evalSlot0PairRiskQ32(
                int256(v0) - int256((tv * W_0) / BPS),
                int256(v1) - int256((tv * W_1) / BPS),
                int256(v2) - int256((tv * W_2) / BPS),
                int256(v3) - int256((tv * W_3) / BPS),
                int256(v4) - int256((tv * W_4) / BPS),
                inIdx,
                outIdx
            );
        }

        uint256 pIn = inIdx == 0 ? WAD : (inIdx == 1 ? p1 : (inIdx == 2 ? p2 : (inIdx == 3 ? p3 : p4)));
        uint256 pOut = outIdx == 0 ? WAD : (outIdx == 1 ? p1 : (outIdx == 2 ? p2 : (outIdx == 3 ? p3 : p4)));

        // Unified Slot-1 update: computes spread, enforces true cross-tx same-block SLAC, and writes ONE SSTORE!
        amountOutNative = _priceEnforceSlacAndUpdateSlot1(
            inIdx, outIdx, amountInNative, outBalNative, pIn, pOut, szIn, szOut, pairVarQ32, baseSpreadBpsE2, floorSpreadBpsE2
        );

        // Persist ALL 5 balances in ONE single warm SSTORE (2 SSTOREs total on Tx #2..#N!)
        unchecked {
            uint256 inShift = uint256(inIdx) * 51;
            uint256 inUnits = amountInNative / _balUnit(inIdx);
            uint256 buOut = _balUnit(outIdx);
            uint256 outUnits = (amountOutNative + buOut - 1) / buOut;
            if (outUnits > outBalUnits) revert InsufficientSpotBalance();
            uint256 nextIn = ((sb >> inShift) & MASK51) + inUnits;
            if (nextIn > MASK51) revert BalanceOverflow();
            sb = (sb & ~(MASK51 << inShift)) | (nextIn << inShift);
            sb = (sb & ~(MASK51 << outShift)) | ((outBalUnits - outUnits) << outShift);
            slotBal = sb;
        }
    }

    function _priceEnforceSlacAndUpdateSlot1(
        uint8 inIdx,
        uint8 outIdx,
        uint256 amountInNative,
        uint256 outBalNative,
        uint256 pIn,
        uint256 pOut,
        int256 szIn,
        int256 szOut,
        uint256 pairVarQ32,
        uint256 baseSpreadBpsE2,
        uint256 floorSpreadBpsE2
    ) internal returns (uint256 amountOutNative) {
        unchecked {
            uint256 inUsdWad = ((amountInNative * _scale(inIdx)) * pIn) / WAD;

            int256 psiIn = (szIn * 90) / int256(WAD);
            int256 psiOut = (szOut * 90) / int256(WAD);
            if (psiIn > 600) psiIn = 600; else if (psiIn < -600) psiIn = -600;
            if (psiOut > 600) psiOut = 600; else if (psiOut < -600) psiOut = -600;
            int256 skewBpsE2 = psiIn - psiOut;

            uint256 s1Raw = slot1State;
            (
                uint40 tLastMs,
                uint24 lamBuy,
                uint24 lamSell,
                int24 imbSigned,
                uint24 rebE4,
                uint32 lastBlk,
                uint64 slacBits
            ) = s1Raw.unpackSlot1State();
            uint48 jumpBits44 = s1Raw.unpackSlot1JumpBits();
            uint256 tJump;
            assembly ("memory-safe") { tJump := tload(TSLOT_INTRA_TX_JUMP_RET) }
            if ((tJump >> 48) == 1) {
                jumpBits44 = uint48(tJump & 0xfffffffffff);
            }

            // Asymmetric directional jump shield (0 extra SLOAD/SSTORE — packed in Slot 1 bits [0..43]!):
            // Protects against continuation LVR when outIdx jumped up relative to inIdx (0.72x innovation).
            int256 relJump01Bps = _unpackJumpRet01Bps(jumpBits44, outIdx) - _unpackJumpRet01Bps(jumpBits44, inIdx);
            uint256 dirShieldBpsE2 = relJump01Bps > 0 ? (uint256(relJump01Bps) * 72) / 10 : 0;
            if (dirShieldBpsE2 > 4_000) dirShieldBpsE2 = 4_000; // cap +40 bps single-block jump shield

            uint40 nowMs = uint40(block.timestamp * 1000);
            uint256 dtMs = nowMs > tLastMs ? uint256(nowMs - tLastMs) : 0;
            uint256 decayWad = MizanSlotMath.expDecayShrPade22(dtMs * 6e14);

            uint256 mu = 1500;
            uint256 lb = mu + ((lamBuy > mu ? uint256(lamBuy) - mu : 0) * decayWad) / WAD;
            uint256 ls = mu + ((lamSell > mu ? uint256(lamSell) - mu : 0) * decayWad) / WAD;
            bool isRiskyBuy = (outIdx != 0 && inIdx == 0) || (outIdx > inIdx && inIdx != 0);
            uint256 toxicEx = isRiskyBuy ? (lb > mu ? lb - mu : 0) : (ls > mu ? ls - mu : 0);
            if (toxicEx > 100_000) toxicEx = 100_000;
            uint256 hawkesBpsE2 = (toxicEx * 85) / 10_000;

            uint256 phiGweiE3 = safePriorityFeeMilliGwei();
            uint256 mevTaxBpsE2 = 0;
            if (phiGweiE3 >= 3_000) {
                mevTaxBpsE2 = 250_000;
            } else if (phiGweiE3 > 0) {
                mevTaxBpsE2 = (25 * phiGweiE3) / 10 + (380 * phiGweiE3 * phiGweiE3) / 10_000;
                if (mevTaxBpsE2 > 250_000) mevTaxBpsE2 = 250_000;
            }

            uint256 quadBpsE2 = ((((pairVarQ32 * inUsdWad) >> 32) * 42) + 1e21 - 1) / 1e21;
            uint256 linBpsE2 = ((inUsdWad * 105) + 1e21 - 1) / 1e21;

            int256 grossE2 = int256(baseSpreadBpsE2 + dirShieldBpsE2 + hawkesBpsE2 + mevTaxBpsE2 + quadBpsE2 + linBpsE2) + skewBpsE2;
            if (grossE2 < int256(floorSpreadBpsE2)) grossE2 = int256(floorSpreadBpsE2);

            if (uint32(block.number) > lastBlk) {
                rebE4 = uint24((uint256(rebE4) * 80) / 100);
                slacBits = 0; // Reset cross-tx same-block SLAC counters strictly on new block!
                lastBlk = uint32(block.number);
            }

            uint256 rebateBpsE2 = 0;
            if (phiGweiE3 == 0 && rebE4 > 500 && szIn < szOut) {
                uint256 headroom = uint256(grossE2) > floorSpreadBpsE2 ? uint256(grossE2) - floorSpreadBpsE2 : 0;
                if (headroom > 5) {
                    uint256 maxPay = (inUsdWad * headroom) / 1e20;
                    uint256 payE4 = rebE4 < maxPay ? uint256(rebE4) : maxPay;
                    if (payE4 > 50) {
                        rebateBpsE2 = (payE4 * 1e20) / inUsdWad;
                        rebE4 -= uint24(payE4);
                    }
                }
            }

            uint256 netSpreadE2 = uint256(grossE2) > rebateBpsE2 ? uint256(grossE2) - rebateBpsE2 : floorSpreadBpsE2;
            if (netSpreadE2 < MIN_SPREAD_FLOOR_BPS) netSpreadE2 = MIN_SPREAD_FLOOR_BPS;
            if (netSpreadE2 > 500_000) netSpreadE2 = 500_000;

            uint256 outUsdWad = (inUsdWad * (1_000_000 - netSpreadE2)) / 1_000_000;
            amountOutNative = ((outUsdWad * WAD) / pOut) / _scale(outIdx);
            if (amountOutNative == 0 || amountOutNative > outBalNative) revert InsufficientSpotBalance();

            // Enforce single-swap & cumulative cross-tx same-block SLAC cap inside Slot 1 (0 extra SSTORE!)
            uint256 singleCap = (outIdx == 0) ? HUB_SINGLE_CAP_PERMILLE : PERIPH_BLOCK_CAP_PERMILLE;
            uint256 blockCap = (outIdx == 0) ? HUB_BLOCK_CAP_PERMILLE : PERIPH_BLOCK_CAP_PERMILLE;
            uint256 outPM = (amountOutNative * 1000 + outBalNative - 1) / outBalNative;
            if (outPM > singleCap) revert SameBlockSlacCapExceeded();
            uint256 slShift = uint256(outIdx) * 11;
            uint256 nextUsed = ((uint256(slacBits) >> slShift) & 0x7ff) + outPM;
            if (nextUsed > blockCap) revert SameBlockSlacCapExceeded();
            slacBits = uint64((uint256(slacBits) & ~(uint256(0x7ff) << slShift)) | (nextUsed << slShift));

            uint256 jump = ((inUsdWad * 5000) + (350 * WAD - 1)) / (350 * WAD);
            if (isRiskyBuy) lb = lb + jump > 500_000 ? 500_000 : lb + jump;
            else ls = ls + jump > 500_000 ? 500_000 : ls + jump;

            if (mevTaxBpsE2 > 0) {
                uint256 taxE4 = (inUsdWad * mevTaxBpsE2) / 1e20;
                uint256 nr = uint256(rebE4) + taxE4;
                rebE4 = nr > 250_000 ? 250_000 : uint24(nr);
            }
            slot1State = MizanSlotMath.packSlot1StateWithJump(
                nowMs, uint24(lb), uint24(ls), imbSigned, rebE4, lastBlk, slacBits, jumpBits44
            );
        }
    }
}
