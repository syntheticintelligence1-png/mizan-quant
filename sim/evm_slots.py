"""Exact EVM 1-slot bit-packing verification & gas accounting primitives.

Enforces Project MIZAN's hard on-chain storage constraints:
- Covariance state MUST fit in ONE bytes32 (256-bit) storage slot.
- Hawkes toxicity state MUST fit in ONE uint256 (256-bit) storage slot.
- Strict pure-spot (zero debt/riba/perps/shorts) balance invariant: q_k >= 0.
"""
from __future__ import annotations

import struct
import numpy as np


MASK_64 = (1 << 64) - 1
MASK_256 = (1 << 256) - 1


def verify_bytes32(slot: bytes) -> bytes:
    """Assert that a packed covariance slot is strictly 32 bytes (256 bits)."""
    if not isinstance(slot, (bytes, bytearray)) or len(slot) != 32:
        raise ValueError(f"Covariance slot must be exactly 32 bytes, got {type(slot).__name__} len={len(slot) if hasattr(slot, '__len__') else 'N/A'}")
    return bytes(slot)


def verify_uint256(slot: int) -> int:
    """Assert that a packed Hawkes state fits strictly in one uint256 slot."""
    if not isinstance(slot, int) or isinstance(slot, bool) or slot < 0 or slot > MASK_256:
        raise ValueError(f"Hawkes slot must be an int in [0, 2^256-1], got {slot!r}")
    return slot


def pack_cov_int16_linear(cov: np.ndarray, scale: float = 1e4) -> bytes:
    """Naive baseline packing from pasted MIZAN v0 spec:
    15 upper-triangular entries of 5x5 symmetric Sigma quantized linearly as int16 (240 bits) + 2 zero bytes.
    """
    assert cov.shape == (5, 5), "Expected 5x5 covariance matrix"
    vals = []
    for i in range(5):
        for j in range(i, 5):
            q = int(np.round(cov[i, j] * scale))
            q = max(-32768, min(32767, q))
            vals.append(q)
    # 15 int16 = 30 bytes + 2 bytes for scale exponent / padding -> 32 bytes
    return struct.pack(">15hH", *vals, int(min(65535, max(1, round(scale)))))


def unpack_cov_int16_linear(slot: bytes) -> np.ndarray:
    """Unpack naive linear int16 bytes32 covariance slot."""
    slot = verify_bytes32(slot)
    unpacked = struct.unpack(">15hH", slot)
    vals = unpacked[:15]
    scale = float(max(1, unpacked[15]))
    cov = np.zeros((5, 5), dtype=np.float64)
    idx = 0
    for i in range(5):
        for j in range(i, 5):
            v = vals[idx] / scale
            cov[i, j] = v
            cov[j, i] = v
            idx += 1
    return cov


def pack_hawkes_uint256(t_last_ms: int, lam_buy_fp: int, lam_sell_fp: int, imb_signed_fp: int) -> int:
    """Pack four 64-bit fields (t_last_ms, lam_buy, lam_sell, signed_imbalance) into ONE uint256."""
    t_u64 = max(0, min(MASK_64, int(t_last_ms)))
    lb_u64 = max(0, min(MASK_64, int(lam_buy_fp)))
    ls_u64 = max(0, min(MASK_64, int(lam_sell_fp)))
    # Two's complement 64-bit for signed imbalance
    im_s64 = max(-(1 << 63), min((1 << 63) - 1, int(imb_signed_fp)))
    im_u64 = im_s64 & MASK_64
    packed = (t_u64 << 192) | (lb_u64 << 128) | (ls_u64 << 64) | im_u64
    return verify_uint256(packed)


def unpack_hawkes_uint256(slot: int) -> tuple[int, int, int, int]:
    """Unpack one uint256 slot into (t_last_ms, lam_buy_fp, lam_sell_fp, imb_signed_fp)."""
    slot = verify_uint256(slot)
    t_u64 = (slot >> 192) & MASK_64
    lb_u64 = (slot >> 128) & MASK_64
    ls_u64 = (slot >> 64) & MASK_64
    im_u64 = slot & MASK_64
    if im_u64 >= (1 << 63):
        im_s64 = im_u64 - (1 << 64)
    else:
        im_s64 = im_u64
    return int(t_u64), int(lb_u64), int(ls_u64), int(im_s64)


def pade22_decay_v0(u: float) -> float:
    """Literal 2nd-order Padé (2,2) rational approximation of exp(-u) from pasted MIZAN v0 spec.
    WARNING: Rebounds back toward +1.0 for large u = beta * dt (classic Yul trap!).
    """
    u2 = u * u
    num = 1.0 - 0.5 * u + (u2 / 12.0)
    den = 1.0 + 0.5 * u + (u2 / 12.0)
    return num / den if den != 0.0 else 0.0


def check_psd_min_eig(mat: np.ndarray) -> float:
    """Return smallest eigenvalue of a symmetric matrix (negative means broken PSD!)."""
    sym = 0.5 * (mat + mat.T)
    return float(np.linalg.eigvalsh(sym)[0])
