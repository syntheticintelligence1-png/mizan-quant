"""Shared workspace plotting palette and conventions for Project MIZAN."""
from __future__ import annotations

try:
    from qualia import colors as qcolors
    PALETTE = {
        "baseline": qcolors.theme_gray,
        "best": qcolors.theme_blue,
        "challenger": qcolors.theme_orange,
        "exploit": qcolors.theme_red,
        "safe": qcolors.theme_green,
        "regime_a": qcolors.theme_blue,
        "regime_b": qcolors.theme_red,
        "regime_c": qcolors.theme_purple,
        "regime_d": qcolors.theme_green,
        "legacy": qcolors.theme_orange,
        "oracle": qcolors.theme_gray,
    }
except Exception:
    PALETTE = {
        "baseline": "#6B7280",
        "best": "#2563EB",
        "challenger": "#EA580C",
        "exploit": "#DC2626",
        "safe": "#16A34A",
        "regime_a": "#2563EB",
        "regime_b": "#DC2626",
        "regime_c": "#7C3AED",
        "regime_d": "#16A34A",
        "legacy": "#EA580C",
        "oracle": "#6B7280",
    }

REGIME_LABELS = {
    "A_elysium_normal": "A: Elysium Normal",
    "B_flash_crash": "B: -35% Flash Crash",
    "C_unichain_tee": "C: Unichain TEE",
    "D_mixed_vol_tier1": "D: Mixed-Vol FX/Gold",
}
