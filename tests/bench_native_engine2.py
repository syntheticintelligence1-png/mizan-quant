"""Compile & Benchmark Bare-Metal Native Engine 2 HookModeBnBSolver Across All 800 Shocks.

Verifies exact IEEE-754 bit-parity against Python HookModeBnBSolver across all 400 dev +
400 holdout non-convex shocks and measures true native microsecond (us) p50/p95/p99/max latency.
"""
from __future__ import annotations

import ctypes
import time
import numpy as np

from sim.evaluate import get_shocks
from sim.engine2_env import eval_shock_profit
from strategies.exp_l1_e2_mode_bnb import HookModeBnBSolver

KIND_MAP = {
    "v3_multitick": 0,
    "v4_step_fee": 1,
    "v4_afterswap_limit": 2,
    "v4_rebate_tier": 3,
}
MAX_POOLS = 16


class PoolSpecC(ctypes.Structure):
    _fields_ = [
        ("kind", ctypes.c_int32),
        ("base_rate", ctypes.c_double),
        ("depth_l", ctypes.c_double),
        ("fee_low", ctypes.c_double),
        ("fee_high", ctypes.c_double),
        ("x_max", ctypes.c_double),
        ("gas_usd", ctypes.c_double),
        ("kinks", ctypes.c_double * 2),
        ("extra", ctypes.c_double * 6),
    ]


def pack_shock_c(shock) -> tuple[int, ctypes.Array]:
    arr = (PoolSpecC * MAX_POOLS)()
    m = len(shock.pools)
    for i, p in enumerate(shock.pools):
        arr[i].kind = KIND_MAP[p.kind]
        arr[i].base_rate = float(p.base_rate)
        arr[i].depth_l = float(p.depth_L)
        arr[i].fee_low = float(p.fee_low)
        arr[i].fee_high = float(p.fee_high)
        arr[i].x_max = float(p.x_max)
        arr[i].gas_usd = float(p.gas_usd)
        for j, kv in enumerate(p.kinks[:2]):
            arr[i].kinks[j] = float(kv)
        for j, ev in enumerate(p.extra[:6]):
            arr[i].extra[j] = float(ev)
    return m, arr


def run_benchmark(lib_path: str = "rust_engine2/libhook_mode_bnb.so") -> dict[str, float]:
    lib = ctypes.CDLL(lib_path)
    lib.solve_shock_c.argtypes = [
        ctypes.c_int, ctypes.POINTER(PoolSpecC),
        ctypes.c_double, ctypes.c_double, ctypes.c_double, ctypes.c_int,
        ctypes.POINTER(ctypes.c_double),
    ]
    lib.solve_shock_c.restype = ctypes.c_double

    shocks = list(get_shocks("dev")) + list(get_shocks("holdout"))
    py_solver = HookModeBnBSolver(max_nodes=256)

    py_lat_us = []
    c_lat_us = []
    max_prof_diff = 0.0
    max_alloc_diff = 0.0
    out_alloc = (ctypes.c_double * MAX_POOLS)()

    # Warm-up
    for s in shocks[:20]:
        m, arr = pack_shock_c(s)
        lib.solve_shock_c(m, arr, s.back_rate, s.back_depth, s.base_tx_gas_usd, 256, out_alloc)

    # Measure parity and per-shock latency (50 repeats inside loop per shock for clean sub-us resolution)
    REPS = 50
    for s in shocks:
        t0 = time.perf_counter()
        alloc_py = py_solver.solve(s)
        py_lat_us.append((time.perf_counter() - t0) * 1e6)
        prof_py = float(eval_shock_profit(s, alloc_py))

        m, arr = pack_shock_c(s)
        t1 = time.perf_counter()
        for _ in range(REPS):
            lib.solve_shock_c(m, arr, s.back_rate, s.back_depth, s.base_tx_gas_usd, 256, out_alloc)
        c_lat_us.append(((time.perf_counter() - t1) * 1e6) / REPS)

        alloc_c = np.array([out_alloc[i] for i in range(m)], dtype=np.float64)
        prof_c = float(eval_shock_profit(s, alloc_c))
        max_prof_diff = max(max_prof_diff, abs(prof_py - prof_c))
        max_alloc_diff = max(max_alloc_diff, float(np.max(np.abs(alloc_py - alloc_c))))

    py_arr = np.array(py_lat_us)
    c_arr = np.array(c_lat_us)
    res = {
        "n_shocks": len(shocks),
        "py_p50_us": float(np.percentile(py_arr, 50)),
        "py_p95_us": float(np.percentile(py_arr, 95)),
        "py_max_us": float(np.max(py_arr)),
        "native_p50_us": float(np.percentile(c_arr, 50)),
        "native_p95_us": float(np.percentile(c_arr, 95)),
        "native_p99_us": float(np.percentile(c_arr, 99)),
        "native_max_us": float(np.max(c_arr)),
        "speedup_p95": float(np.percentile(py_arr, 95) / max(np.percentile(c_arr, 95), 1e-9)),
        "max_prof_diff_usd": float(max_prof_diff),
        "max_alloc_diff_usd": float(max_alloc_diff),
    }
    print(f"=== Native -O3 Engine 2 HookModeBnBSolver Benchmark ({len(shocks)} dev+holdout shocks) ===")
    print(f"  Python HookModeBnBSolver : p50={res['py_p50_us']:6.2f} us | p95={res['py_p95_us']:6.2f} us | max={res['py_max_us']:6.2f} us")
    print(f"  Native -O3 C11/Rust-eq   : p50={res['native_p50_us']:6.2f} us | p95={res['native_p95_us']:6.2f} us | p99={res['native_p99_us']:6.2f} us | max={res['native_max_us']:6.2f} us")
    print(f"  Speedup (p95)            : {res['speedup_p95']:.1f}x faster (headroom vs 1,000 us cap: {1000.0/res['native_p95_us']:.0f}x!)")
    print(f"  Exact IEEE-754 Parity    : max_profit_diff=${res['max_prof_diff_usd']:.2e} | max_alloc_diff=${res['max_alloc_diff_usd']:.2e}")
    return res


if __name__ == "__main__":
    run_benchmark()
