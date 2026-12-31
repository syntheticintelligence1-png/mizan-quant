// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title MizanSlotMath
/// @notice Ultra-low-gas bit-packed Yul math for Project MIZAN v2.1 (Cancun EVM).
/// @dev Zero heap allocations, zero SDIV in Slot-0 matrix multiply (exact Q32 SAR arithmetic),
///      and unified Slot 1 packing combining Hawkes + rebate + block lock + 5x11b cross-tx SLAC!
library MizanSlotMath {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant LN2_WAD = 693147180559945309;
    uint256 internal constant TWELVE_WAD = 12e18;

    /// @notice Strictly monotone, overflow-proof Yul approximation of exp(-xWad / 1e18) * 1e18.
    function expDecayShrPade22(uint256 xWad) internal pure returns (uint256 resWad) {
        assembly ("memory-safe") {
            switch iszero(xWad)
            case 1 {
                resWad := WAD
            }
            default {
                let k := div(xWad, LN2_WAD)
                switch lt(k, 64)
                case 0 {
                    resWad := 0
                }
                default {
                    let r := sub(xWad, mul(k, LN2_WAD))
                    let r2 := div(mul(r, r), WAD)
                    let sixR := mul(6, r)
                    let num := add(sub(TWELVE_WAD, sixR), r2)
                    let den := add(add(TWELVE_WAD, sixR), r2)
                    resWad := shr(k, div(mul(num, WAD), den))
                }
            }
        }
    }

    /// @notice Unpack Slot 1 (255 of 256 bits used — Hawkes, rebate, block lock, 5x11b SLAC, AND 4x11b jump shield!):
    ///   [216..255] tLastMs(u40, 34.8yr) | [196..215] lamBuy(u20) | [176..195] lamSell(u20)
    ///   [152..175] imb(s24)             | [132..151] rebateE4(u20) | [100..131] lastBlock(u32)
    ///   [45..99]   5x11b cumulative same-block cross-tx SLAC outflow per-mille (55b)
    ///   [0..43]    4x11b signed single-block Kalman jump returns in 0.1 bps units (44b, +/-102.3 bps)
    function unpackSlot1State(uint256 slot1)
        internal
        pure
        returns (
            uint40 tLastMs,
            uint24 lamBuy,
            uint24 lamSell,
            int24 imbSigned,
            uint24 rebateAccumE4,
            uint32 lastBlock,
            uint64 slacBits55
        )
    {
        assembly ("memory-safe") {
            let m20 := 0xfffff
            tLastMs := shr(216, slot1)
            lamBuy := and(shr(196, slot1), m20)
            lamSell := and(shr(176, slot1), m20)
            imbSigned := signextend(2, and(shr(152, slot1), 0xffffff))
            rebateAccumE4 := and(shr(132, slot1), m20)
            lastBlock := and(shr(100, slot1), 0xffffffff)
            slacBits55 := and(shr(45, slot1), 0x7fffffffffffff) // 55 bits
        }
    }

    function unpackSlot1JumpBits(uint256 slot1) internal pure returns (uint48 jumpBits44) {
        assembly ("memory-safe") {
            jumpBits44 := and(slot1, 0xfffffffffff) // 44 bits [0..43]
        }
    }

    function packSlot1State(
        uint40 tLastMs,
        uint24 lamBuy,
        uint24 lamSell,
        int24 imbSigned,
        uint24 rebateAccumE4,
        uint32 lastBlock,
        uint64 slacBits55
    ) internal pure returns (uint256 slot1) {
        assembly ("memory-safe") {
            let m20 := 0xfffff
            slot1 := or(shl(216, tLastMs), shl(196, and(lamBuy, m20)))
            slot1 := or(slot1, shl(176, and(lamSell, m20)))
            slot1 := or(slot1, shl(152, and(imbSigned, 0xffffff)))
            slot1 := or(slot1, shl(132, and(rebateAccumE4, m20)))
            slot1 := or(slot1, shl(100, and(lastBlock, 0xffffffff)))
            slot1 := or(slot1, shl(45, and(slacBits55, 0x7fffffffffffff)))
        }
    }

    function packSlot1StateWithJump(
        uint40 tLastMs,
        uint24 lamBuy,
        uint24 lamSell,
        int24 imbSigned,
        uint24 rebateAccumE4,
        uint32 lastBlock,
        uint64 slacBits55,
        uint48 jumpBits44
    ) internal pure returns (uint256 slot1) {
        assembly ("memory-safe") {
            let m20 := 0xfffff
            slot1 := or(shl(216, tLastMs), shl(196, and(lamBuy, m20)))
            slot1 := or(slot1, shl(176, and(lamSell, m20)))
            slot1 := or(slot1, shl(152, and(imbSigned, 0xffffff)))
            slot1 := or(slot1, shl(132, and(rebateAccumE4, m20)))
            slot1 := or(slot1, shl(100, and(lastBlock, 0xffffffff)))
            slot1 := or(slot1, shl(45, and(slacBits55, 0x7fffffffffffff)))
            slot1 := or(slot1, and(jumpBits44, 0xfffffffffff))
        }
    }

    function packSlot2Anchors(int64[4] memory logPQ24) internal pure returns (uint256 slot2) {
        assembly ("memory-safe") {
            let m48 := 0xffffffffffff
            slot2 := or(
                or(shl(144, and(mload(logPQ24), m48)), shl(96, and(mload(add(logPQ24, 32)), m48))),
                or(shl(48, and(mload(add(logPQ24, 64)), m48)), and(mload(add(logPQ24, 96)), m48))
            )
        }
    }

    /// @notice Pack 4 x uint64 prices scaled at 1e8 USD precision into Slot 2 (exact 256 bits) for once-per-block Kalman.
    function packSlot2Prices1e8(uint64 p1, uint64 p2, uint64 p3, uint64 p4) internal pure returns (uint256 slot2) {
        assembly ("memory-safe") {
            slot2 := or(
                or(shl(192, p1), shl(128, p2)),
                or(shl(64, p3), p4)
            )
        }
    }

    function unpackSlot2Prices1e8(uint256 slot2)
        internal
        pure
        returns (uint64 p1, uint64 p2, uint64 p3, uint64 p4)
    {
        assembly ("memory-safe") {
            let m64 := 0xffffffffffffffff
            p1 := and(shr(192, slot2), m64)
            p2 := and(shr(128, slot2), m64)
            p3 := and(shr(64, slot2), m64)
            p4 := and(slot2, m64)
        }
    }

    /// @notice Ultra-fast Q32 Yul evaluation of Slot 0 zero-sqrt unit-Cholesky covariance.
    /// @dev Uses Horner 4th-order minimax 2^f in Q32 (0 DIVs, <2e-5 err) and pure SAR(32) math (0 SDIVs).
    function evalSlot0PairRiskQ32(
        bytes32 slot0,
        int256 z0,
        int256 z1,
        int256 z2,
        int256 z3,
        int256 z4,
        uint256 inIdx,
        uint256 outIdx
    ) internal pure returns (int256 szIn, int256 szOut, uint256 pairVarQ32) {
        assembly ("memory-safe") {
            let base := mload(0x40)
            mstore(add(base, 800), z0)
            mstore(add(base, 832), z1)
            mstore(add(base, 864), z2)
            mstore(add(base, 896), z3)
            mstore(add(base, 928), z4)

            for { let i := 0 } lt(i, 5) { i := add(i, 1) } {
                let u16 := and(shr(sub(240, shl(4, i)), slot0), 0xffff)
                let xScaled := sub(add(shl(5, u16), shr(11, u16)), 1572864)
                let k := sar(16, xScaled)
                let f := and(xScaled, 0xffff)
                let p := add(shr(16, mul(41309551, f)), 238388296)
                p := add(shr(16, mul(p, f)), 1031765115)
                p := add(shr(16, mul(p, f)), 2977044472)
                p := add(shr(16, mul(p, f)), 4294967296)

                let di := 0
                switch slt(k, 0)
                case 1 { di := shr(sub(0, k), p) }
                default { di := shl(k, p) }

                let rowBase := add(base, mul(i, 160))
                mstore(add(rowBase, shl(5, i)), di)

                let rowOff := shr(1, mul(i, sub(i, 1)))
                for { let j := 0 } lt(j, i) { j := add(j, 1) } {
                    let raw := signextend(1, and(shr(sub(160, shl(4, add(rowOff, j))), slot0), 0xffff))
                    mstore(add(rowBase, shl(5, j)), sar(11, mul(di, raw)))
                }
            }

            // Unrolled u[0..4] = F^T * z (eliminates inner loop counter overhead!)
            let row0 := base
            let row1 := add(base, 160)
            let row2 := add(base, 320)
            let row3 := add(base, 480)
            let row4 := add(base, 640)

            let u0 := add(
                add(sar(32, mul(mload(row0), z0)), sar(32, mul(mload(row1), z1))),
                add(add(sar(32, mul(mload(row2), z2)), sar(32, mul(mload(row3), z3))), sar(32, mul(mload(row4), z4)))
            )
            let u1 := add(
                add(sar(32, mul(mload(add(row1, 32)), z1)), sar(32, mul(mload(add(row2, 32)), z2))),
                add(sar(32, mul(mload(add(row3, 32)), z3)), sar(32, mul(mload(add(row4, 32)), z4)))
            )
            let u2 := add(
                sar(32, mul(mload(add(row2, 64)), z2)),
                add(sar(32, mul(mload(add(row3, 64)), z3)), sar(32, mul(mload(add(row4, 64)), z4)))
            )
            let u3 := add(sar(32, mul(mload(add(row3, 96)), z3)), sar(32, mul(mload(add(row4, 96)), z4)))
            let u4 := sar(32, mul(mload(add(row4, 128)), z4))

            mstore(add(base, 960), u0)
            mstore(add(base, 992), u1)
            mstore(add(base, 1024), u2)
            mstore(add(base, 1056), u3)
            mstore(add(base, 1088), u4)

            let rowIn := add(base, mul(inIdx, 160))
            let rowOut := add(base, mul(outIdx, 160))
            szIn := 0
            szOut := 0
            pairVarQ32 := 0
            let maxIdx := inIdx
            if gt(outIdx, maxIdx) { maxIdx := outIdx }
            for { let j := 0 } iszero(gt(j, maxIdx)) { j := add(j, 1) } {
                let off := shl(5, j)
                let uj := mload(add(base, add(960, off)))
                let fin := 0
                if iszero(gt(j, inIdx)) { fin := mload(add(rowIn, off)) }
                let fout := 0
                if iszero(gt(j, outIdx)) { fout := mload(add(rowOut, off)) }
                szIn := add(szIn, sar(32, mul(fin, uj)))
                szOut := add(szOut, sar(32, mul(fout, uj)))
                let diff := sub(fin, fout)
                pairVarQ32 := add(pairVarQ32, shr(32, mul(diff, diff)))
            }
        }
    }
}
