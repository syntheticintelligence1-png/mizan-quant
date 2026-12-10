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

/// @title MizanV2Hook
/// @notice Production Uniswap v4 Custom-Accounting (`beforeSwapReturnDelta`) Hook for Project MIZAN v2.1.
/// @dev Ultra-compact Cancun EVM storage architecture:
///   - **Slot 0 (`slot0Cov`, bytes32)**: Zero-sqrt unit-Cholesky 5x5 covariance (unrolled Q32 SAR Yul).
///   - **Slot 1 (`slot1State`, uint256)**: Unified hot slot packing Hawkes + rebate + block lock +
///     ALL FIVE 11-bit cross-transaction same-block SLAC counters (211 bits total)!
///   - **Slot 2 (`slot2Anchors`, uint256)**: Once-per-block Tier-1 Kalman log-price anchors (0 touch on Tx #2..#N).
///   - **Slot 3 (`slot3BlockCache`, uint256)**: Block-scoped cross-tx HyperCore `spotPx` cache ONLY
///     (`cachedBlock(32b) | 4x rawSpotPx(168b)`). Written ONCE per block on Tx #1, **100% READ-ONLY**
///     on HyperEVM Tx #2..#N (saves 2,900 SSTORE gas!), and **COMPLETELY SKIPPED** on Unichain (saves 5,000 gas!).
///   - **Slot 4 (`slotBal`, uint256)**: All 5 authenticated internal spot balances (`5 x uint51`).
///   - **EIP-1153 Transient Storage (`TLOAD`/`TSTORE`)**: Strictly transaction-scoped intra-tx multi-hop cache.
contract MizanV2Hook {
    using MizanSlotMath for bytes32;
    using MizanSlotMath for uint256;

    uint160 public constant BEFORE_SWAP_FLAG = 1 << 7;               // 0x0080
    uint160 public constant BEFORE_SWAP_RETURNS_DELTA_FLAG = 1 << 3; // 0x0008
    uint160 public constant REQUIRED_HOOK_FLAGS = BEFORE_SWAP_FLAG | BEFORE_SWAP_RETURNS_DELTA_FLAG; // 0x0088
    uint160 public constant ALL_HOOK_MASK = (1 << 14) - 1;
    bytes4 public constant BEFORE_SWAP_SELECTOR = 0x575e24b4;

    address public immutable POOL_MANAGER;
    address public immutable OWNER;
    address public immutable HYPERCORE_PRECOMPILE;
    bool public immutable IS_UNICHAIN_TEE;
    uint8 public immutable TIER1_DONOR_MASK;

    address public immutable ASSET_0;
    address public immutable ASSET_1;
    address public immutable ASSET_2;
    address public immutable ASSET_3;
    address public immutable ASSET_4;

    uint64 public immutable SCALE_0;
    uint64 public immutable SCALE_1;
    uint64 public immutable SCALE_2;
    uint64 public immutable SCALE_3;
    uint64 public immutable SCALE_4;

    uint64 public immutable BAL_UNIT_0;
    uint64 public immutable BAL_UNIT_1;
    uint64 public immutable BAL_UNIT_2;
    uint64 public immutable BAL_UNIT_3;
    uint64 public immutable BAL_UNIT_4;

    uint64 public immutable BAL_TO_WAD_0;
    uint64 public immutable BAL_TO_WAD_1;
    uint64 public immutable BAL_TO_WAD_2;
    uint64 public immutable BAL_TO_WAD_3;
    uint64 public immutable BAL_TO_WAD_4;

    uint64 public immutable PX_SCALE_1;
    uint64 public immutable PX_SCALE_2;
    uint64 public immutable PX_SCALE_3;
    uint64 public immutable PX_SCALE_4;

    uint32 public immutable SPOT_ID_1;
    uint32 public immutable SPOT_ID_2;
    uint32 public immutable SPOT_ID_3;
    uint32 public immutable SPOT_ID_4;

    uint16 public immutable W_0;
    uint16 public immutable W_1;
    uint16 public immutable W_2;
    uint16 public immutable W_3;
    uint16 public immutable W_4;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 1e4;
    uint256 internal constant MASK51 = (1 << 51) - 1;
    uint256 internal constant HUB_SINGLE_CAP_PERMILLE = 330;
    uint256 internal constant HUB_BLOCK_CAP_PERMILLE = 990;
    uint256 internal constant PERIPH_BLOCK_CAP_PERMILLE = 900;
    uint256 internal constant MIN_SPREAD_FLOOR_BPS = 65;

    uint256 internal constant TSLOT_INTRA_TX_PX_FLAG =
        0x7f6c9a2e4d18b3c0a5e91f28d4b7c6018e2a3f5091d4c2b8a7e6f01234567810;
    uint256 internal constant TSLOT_INTRA_TX_PX_PACKED =
        0x7f6c9a2e4d18b3c0a5e91f28d4b7c6018e2a3f5091d4c2b8a7e6f01234567811;

    bytes32 public slot0Cov;
    uint256 public slot1State;      // Hawkes + rebate + block lock + 5x11b cross-tx SLAC!
    uint256 public slot2Anchors;    // Once-per-block Tier-1 anchors
    uint256 public slot3BlockCache; // Block-scoped HyperCore price cache (READ-ONLY on Tx #2..#N, skipped on Unichain!)
    uint256 public slotBal;         // All 5 authenticated internal balances (5 x uint51)

    error Unauthorized();
    error InvalidHookAddressFlags(uint160 actualFlags, uint160 requiredFlags);
    error ExactOutputDisabledOnCanary();
    error UnknownPoolToken();
    error PrecompileEmptyReturn();
    error PrecompileZeroPrice();
    error InsufficientSpotBalance();
    error SameBlockSlacCapExceeded();
    error ZeroAmount();
    error InvalidDecimals();
    error BalanceOverflow();

    event CovarianceUpdated(bytes32 indexed newSlot0);

    constructor(
        address _poolManager,
        address _owner,
        address _hyperCorePrecompile,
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

    function recordSpotDeposit(uint8 assetIdx, uint256 amountNative) external onlyOwner {
        if (amountNative == 0) revert ZeroAmount();
        uint256 units = amountNative / _balUnit(assetIdx);
        uint256 shift = uint256(assetIdx) * 51;
        uint256 sb = slotBal;
        uint256 next = ((sb >> shift) & MASK51) + units;
        if (next > MASK51) revert BalanceOverflow();
        slotBal = (sb & ~(MASK51 << shift)) | (next << shift);
    }

    function updateCovarianceSlot0(bytes32 newSlot0) external onlyOwner {
        slot0Cov = newSlot0;
        emit CovarianceUpdated(newSlot0);
    }

    function readHyperCoreRawPx(uint32 spotAssetId) public view returns (uint256 rawPx) {
        address pre = HYPERCORE_PRECOMPILE;
        if (pre == address(0)) revert PrecompileEmptyReturn();
        bool ok;
        uint256 rdSize;
        assembly ("memory-safe") {
            mstore(0x00, spotAssetId)
            ok := staticcall(gas(), pre, 0x00, 0x20, 0x00, 0x20)
            rdSize := returndatasize()
            rawPx := mload(0x00)
        }
        if (!ok || rdSize < 32) revert PrecompileEmptyReturn();
        if (rawPx == 0) revert PrecompileZeroPrice();
    }

    function readHyperCoreSpotPxWad(uint32 spotAssetId, uint8 szDec) public view returns (uint256) {
        return readHyperCoreRawPx(spotAssetId) * (10 ** uint256(10 + szDec));
    }

    /// @notice Two-tier HyperCore price reader:
    ///   - Tier 1 (EIP-1153 TLOAD): intra-tx multi-hop hit (0 SLOAD, 0 staticcall).
    ///   - Tier 2 (Slot 3 read-only SLOAD): cross-tx same-block hit (0 SSTORE, 0 staticcall!).
    ///   - Miss (Tx #1 of new block): 4 cold staticcalls + 1 SSTORE to Slot 3.
    function _getHyperCorePrices() internal returns (uint256 p1, uint256 p2, uint256 p3, uint256 p4) {
        uint256 mask42 = (1 << 42) - 1;
        uint256 tHit;
        uint256 tPacked;
        assembly ("memory-safe") {
            tHit := tload(TSLOT_INTRA_TX_PX_FLAG)
            tPacked := tload(TSLOT_INTRA_TX_PX_PACKED)
        }
        unchecked {
            if (tHit == 1) {
                p1 = (tPacked & mask42) * PX_SCALE_1;
                p2 = ((tPacked >> 42) & mask42) * PX_SCALE_2;
                p3 = ((tPacked >> 84) & mask42) * PX_SCALE_3;
                p4 = ((tPacked >> 126) & mask42) * PX_SCALE_4;
                return (p1, p2, p3, p4);
            }
            uint256 s3 = slot3BlockCache;
            if (uint32(s3 >> 224) == uint32(block.number)) {
                uint256 pxBits = s3 & ((1 << 168) - 1);
                p1 = (pxBits & mask42) * PX_SCALE_1;
                p2 = ((pxBits >> 42) & mask42) * PX_SCALE_2;
                p3 = ((pxBits >> 84) & mask42) * PX_SCALE_3;
                p4 = ((pxBits >> 126) & mask42) * PX_SCALE_4;
                assembly ("memory-safe") {
                    tstore(TSLOT_INTRA_TX_PX_FLAG, 1)
                    tstore(TSLOT_INTRA_TX_PX_PACKED, pxBits)
                }
                return (p1, p2, p3, p4);
            }
            uint256 r1 = readHyperCoreRawPx(SPOT_ID_1);
            uint256 r2 = readHyperCoreRawPx(SPOT_ID_2);
            uint256 r3 = readHyperCoreRawPx(SPOT_ID_3);
            uint256 r4 = readHyperCoreRawPx(SPOT_ID_4);
            p1 = r1 * PX_SCALE_1;
            p2 = r2 * PX_SCALE_2;
            p3 = r3 * PX_SCALE_3;
            p4 = r4 * PX_SCALE_4;
            uint256 newPxBits = (r1 & mask42) | ((r2 & mask42) << 42) | ((r3 & mask42) << 84) | ((r4 & mask42) << 126);
            slot3BlockCache = (uint256(uint32(block.number)) << 224) | newPxBits;
            assembly ("memory-safe") {
                tstore(TSLOT_INTRA_TX_PX_FLAG, 1)
                tstore(TSLOT_INTRA_TX_PX_PACKED, newPxBits)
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

        uint256 amountInNative;
        unchecked { amountInNative = uint256(-params.amountSpecified); }
        uint8 inIdx = _lookupAssetIndex(params.zeroForOne ? key.currency0 : key.currency1);
        uint8 outIdx = _lookupAssetIndex(params.zeroForOne ? key.currency1 : key.currency0);

        uint256 p1; uint256 p2; uint256 p3; uint256 p4;
        if (HYPERCORE_PRECOMPILE != address(0)) {
            (p1, p2, p3, p4) = _getHyperCorePrices();
        } else {
            // Unichain path: zero-copy calldata load (0 abi.decode memory alloc, 0 Slot-3 touch!)
            assembly ("memory-safe") {
                let off := hookData.offset
                p1 := calldataload(add(off, 32))
                p2 := calldataload(add(off, 64))
                p3 := calldataload(add(off, 96))
                p4 := calldataload(add(off, 128))
            }
        }

        uint256 amountOutNative = _executeHotSwap(inIdx, outIdx, amountInNative, p1, p2, p3, p4, 180, 100);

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

            (
                uint40 tLastMs,
                uint24 lamBuy,
                uint24 lamSell,
                int24 imbSigned,
                uint24 rebE4,
                uint32 lastBlk,
                uint64 slacBits
            ) = slot1State.unpackSlot1State();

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
            if (phiGweiE3 > 0) {
                mevTaxBpsE2 = (25 * phiGweiE3) / 10 + (380 * phiGweiE3 * phiGweiE3) / 10_000;
                if (mevTaxBpsE2 > 250_000) mevTaxBpsE2 = 250_000;
            }

            uint256 quadBpsE2 = ((((pairVarQ32 * inUsdWad) >> 32) * 42) + 1e21 - 1) / 1e21;
            uint256 linBpsE2 = ((inUsdWad * 105) + 1e21 - 1) / 1e21;

            int256 grossE2 = int256(baseSpreadBpsE2 + hawkesBpsE2 + mevTaxBpsE2 + quadBpsE2 + linBpsE2) + skewBpsE2;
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
            slot1State = MizanSlotMath.packSlot1State(nowMs, uint24(lb), uint24(ls), imbSigned, rebE4, lastBlk, slacBits);
        }
    }
}
