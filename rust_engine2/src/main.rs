use std::time::Instant;
use mizan_engine2_bnb::{solve_hook_mode_bnb, PoolSpec, ShockInput, MAX_POOLS};

fn main() {
    // Quick standalone smoke test for `cargo run --release` on a non-convex multi-hook shock
    let zero_pool = PoolSpec {
        kind: 0, base_rate: 1.0, depth_l: 1e5, fee_low: 0.0005, fee_high: 0.003,
        x_max: 50_000.0, gas_usd: 2.0, kinks: [15_000.0, 35_000.0], extra: [0.0; 6],
    };
    let mut pools = [zero_pool; MAX_POOLS];
    pools[0] = PoolSpec {
        kind: 2, base_rate: 1.008, depth_l: 220_000.0, fee_low: 0.0005, fee_high: 0.0005,
        x_max: 55_000.0, gas_usd: 2.4, kinks: [12_000.0, 0.0], extra: [18.5, 1.006, 180_000.0, 0.0, 0.0, 0.0],
    };
    pools[1] = PoolSpec {
        kind: 3, base_rate: 1.005, depth_l: 260_000.0, fee_low: 0.0002, fee_high: 0.0025,
        x_max: 60_000.0, gas_usd: 2.1, kinks: [10_000.0, 32_000.0], extra: [1.002, 0.996, 0.0, 0.0, 0.0, 0.0],
    };
    let shock = ShockInput { n_pools: 2, back_rate: 1.004, back_depth: 1_800_000.0, base_tx_gas_usd: 1.5, pools };
    let mut alloc = [0.0f64; MAX_POOLS];
    let t0 = Instant::now();
    let mut prof = 0.0;
    for _ in 0..10_000 {
        prof = solve_hook_mode_bnb(&shock, &mut alloc, 256);
    }
    let avg_us = t0.elapsed().as_secs_f64() * 1e6 / 10_000.0;
    println!("MIZAN Engine 2 Rust HookModeBnBSolver: gross=${prof:.4}, avg={avg_us:.2} us, alloc={:?}", &alloc[..2]);
}
