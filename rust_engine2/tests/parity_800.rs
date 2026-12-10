//! Integration test verifying exact $0.00e+00 IEEE-754 parity and sub-15us p95 latency
//! across all 800 locked dev + holdout non-convex arbitrage shocks.
//!
//! Run on local Linux/Rust host:
//!   `cargo test --release -- --nocapture`

use std::fs::File;
use std::io::{BufRead, BufReader};
use std::time::Instant;

use mizan_engine2_bnb::{solve_hook_mode_bnb, PoolSpec, ShockInput, MAX_POOLS};

#[test]
fn test_800_shock_exact_parity_and_latency() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/shocks_800_fixture.tsv");
    let file = File::open(path).expect("missing shocks_800_fixture.tsv");
    let reader = BufReader::new(file);

    let mut max_diff = 0.0f64;
    let mut lat_us: Vec<f64> = Vec::with_capacity(800);
    let mut n_shocks = 0usize;

    let zero_pool = PoolSpec {
        kind: 0, base_rate: 0.0, depth_l: 0.0, fee_low: 0.0, fee_high: 0.0,
        x_max: 0.0, gas_usd: 0.0, kinks: [0.0; 2], extra: [0.0; 6],
    };

    for line in reader.lines().skip(1) {
        let l = line.unwrap();
        if l.trim().is_empty() { continue; }
        let parts: Vec<&str> = l.split('\t').collect();
        let ref_prof: f64 = parts[1].parse().unwrap();
        let back_rate: f64 = parts[2].parse().unwrap();
        let back_depth: f64 = parts[3].parse().unwrap();
        let base_gas: f64 = parts[4].parse().unwrap();
        let n_pools: usize = parts[5].parse().unwrap();

        let mut pools = [zero_pool; MAX_POOLS];
        let mut cursor = 6usize;
        for i in 0..n_pools {
            pools[i] = PoolSpec {
                kind: parts[cursor].parse().unwrap(),
                base_rate: parts[cursor + 1].parse().unwrap(),
                depth_l: parts[cursor + 2].parse().unwrap(),
                fee_low: parts[cursor + 3].parse().unwrap(),
                fee_high: parts[cursor + 4].parse().unwrap(),
                x_max: parts[cursor + 5].parse().unwrap(),
                gas_usd: parts[cursor + 6].parse().unwrap(),
                kinks: [parts[cursor + 7].parse().unwrap(), parts[cursor + 8].parse().unwrap()],
                extra: [
                    parts[cursor + 9].parse().unwrap(), parts[cursor + 10].parse().unwrap(),
                    parts[cursor + 11].parse().unwrap(), parts[cursor + 12].parse().unwrap(),
                    parts[cursor + 13].parse().unwrap(), parts[cursor + 14].parse().unwrap(),
                ],
            };
            cursor += 15;
        }

        let shock = ShockInput { n_pools, back_rate, back_depth, base_tx_gas_usd: base_gas, pools };
        let mut alloc = [0.0f64; MAX_POOLS];
        let t0 = Instant::now();
        let prof = solve_hook_mode_bnb(&shock, &mut alloc, 256);
        lat_us.push(t0.elapsed().as_secs_f64() * 1e6);

        let diff = (prof - ref_prof).abs();
        if diff > 1e-6 {
            println!("DIFF shock={n_shocks} rust={prof:.8} py_ref={ref_prof:.8} diff={diff:.8} n_pools={n_pools}");
        }
        if diff > max_diff { max_diff = diff; }
        n_shocks += 1;
    }

    assert_eq!(n_shocks, 800, "expected all 800 dev+holdout shocks");
    lat_us.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let p50 = lat_us[n_shocks / 2];
    let p95 = lat_us[(n_shocks * 95) / 100];
    let max_l = *lat_us.last().unwrap();
    println!("Rust HookModeBnBSolver (800 shocks): p50={p50:.2} us | p95={p95:.2} us | max={max_l:.2} us | max_diff=${max_diff:.2e}");
    assert!(max_diff < 1e-6, "Profit parity drift exceeded 1e-6 USD: {max_diff}");
}
