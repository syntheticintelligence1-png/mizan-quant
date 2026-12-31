//! Shadow-Mode Cycle Evaluator & Direct Base Sequencer (`chainId = 8453`) EIP-1559 Builder.
//!
//! Default operation is strictly `--shadow` (dry-run): evaluates multi-venue 2-hop and 3-hop
//! Halal cycles via exact integer Q64.96 `SwapMath` + `mizan_engine2_bnb::solve_hook_mode_bnb`,
//! computes Base gas cost at live `baseFeePerGas`, and logs telemetry with ZERO broadcasts.
//!
//! `--live` mode builds and signs canonical Type-2 EIP-1559 transactions targeting
//! `MizanZeroCapUnlockExecutor.executeV4UnlockAtomicCycle(...)` on Base sequencer
//! (`https://mainnet-sequencer.base.org`, `chainId = 8453`) — never invoked in shadow/tests.

use std::collections::HashMap;
use std::time::Instant;

use k256::ecdsa::SigningKey;
use mizan_engine2_bnb::PoolSpec;
use ruint::aliases::U256;
use serde::Serialize;
use serde_json::{json, Value};
use tiny_keccak::{Hasher, Keccak};

use crate::feed::BaseFeedTick;
use crate::halal::{
    is_halal_cycle, parse_eth_address, token_decimals, token_symbol, BASE_ADDR_USDC,
    BASE_ADDR_WETH,
};
use crate::swap_math::{
    optimize_cycle_exact_in, solve_multi_venue_with_bnb, sqrt_price_x96_to_price_t1_per_t0,
    CycleLeg, PoolQuoteState,
};

pub const BASE_CHAIN_ID: u64 = 8453;
pub const DEFAULT_BASE_SEQUENCER_RPC: &str = "https://mainnet-sequencer.base.org";
pub const DEFAULT_GAS_LIMIT_CYCLE: u64 = 320_000;
pub const BASE_L1_DA_FEE_USD: f64 = 0.000007;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PoolKeyParam {
    pub currency0: [u8; 20],
    pub currency1: [u8; 20],
    pub fee: u32,
    pub tick_spacing: i32,
    pub hooks: [u8; 20],
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct V3SwapStepParam {
    pub pool: [u8; 20],
    pub zero_for_one: bool,
    pub amount_in: U256,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct V4UnlockCycleParam {
    pub v4_key: PoolKeyParam,
    pub v4_zero_for_one: bool,
    pub v4_amount_specified_neg: bool,
    pub v4_amount_specified_abs: U256,
    pub v3_steps: Vec<V3SwapStepParam>,
    pub profit_token: [u8; 20],
    pub min_profit: U256,
}

// ---------------------------------------------------------------------------
// Keccak256, ABI Encoder & Canonical EIP-1559 RLP Tx Signer
// ---------------------------------------------------------------------------

pub fn keccak256(data: &[u8]) -> [u8; 32] {
    let mut k = Keccak::v256();
    k.update(data);
    let mut out = [0u8; 32];
    k.finalize(&mut out);
    out
}

pub fn fn_selector(sig: &str) -> [u8; 4] {
    let h = keccak256(sig.as_bytes());
    [h[0], h[1], h[2], h[3]]
}

fn abi_word_addr(addr: &[u8; 20]) -> [u8; 32] {
    let mut w = [0u8; 32];
    w[12..32].copy_from_slice(addr);
    w
}

fn abi_word_u256(val: U256) -> [u8; 32] {
    val.to_be_bytes::<32>()
}

fn abi_word_u64(val: u64) -> [u8; 32] {
    abi_word_u256(U256::from(val))
}

fn abi_word_bool(val: bool) -> [u8; 32] {
    abi_word_u64(if val { 1 } else { 0 })
}

fn abi_word_i32(val: i32) -> [u8; 32] {
    let fill = if val < 0 { 0xffu8 } else { 0x00u8 };
    let mut w = [fill; 32];
    w[28..32].copy_from_slice(&val.to_be_bytes());
    w
}

fn abi_word_i256(neg: bool, abs_val: U256) -> [u8; 32] {
    if !neg || abs_val.is_zero() {
        abs_val.to_be_bytes::<32>()
    } else {
        (!abs_val).wrapping_add(U256::from(1u8)).to_be_bytes::<32>()
    }
}

/// Canonical Solidity ABI encoder for:
/// `MizanZeroCapUnlockExecutor.executeV4UnlockAtomicCycle(V4UnlockCycleParams calldata p)`.
///
/// Enforces Gate-5 Halal whitelist on `currency0`, `currency1`, and `profitToken`,
/// and requires `v4AmountSpecified != 0`.
pub fn encode_execute_v4_unlock_atomic_cycle(p: &V4UnlockCycleParam) -> Result<Vec<u8>, String> {
    if p.v4_amount_specified_abs.is_zero() {
        return Err("v4AmountSpecified must be non-zero".to_string());
    }
    let c0_hex = format!("0x{}", hex::encode(p.v4_key.currency0));
    let c1_hex = format!("0x{}", hex::encode(p.v4_key.currency1));
    let pt_hex = format!("0x{}", hex::encode(p.profit_token));
    is_halal_cycle(&[&c0_hex, &c1_hex, &pt_hex]).map_err(|e| format!("halal rejection: {e}"))?;

    let sig = "executeV4UnlockAtomicCycle(((address,address,uint24,int24,address),bool,int256,(address,bool,uint256)[],address,uint256))";
    let sel = fn_selector(sig);

    let mut out = Vec::with_capacity(4 + 32 * (12 + p.v3_steps.len() * 3));
    out.extend_from_slice(&sel);
    // Offset to V4UnlockCycleParams tuple = 0x20 (32)
    out.extend_from_slice(&abi_word_u64(32));

    // Tuple head (10 words = 320 bytes):
    // [0..4]: PoolKey (static)
    out.extend_from_slice(&abi_word_addr(&p.v4_key.currency0));
    out.extend_from_slice(&abi_word_addr(&p.v4_key.currency1));
    out.extend_from_slice(&abi_word_u64((p.v4_key.fee & 0xff_ffff) as u64));
    out.extend_from_slice(&abi_word_i32(p.v4_key.tick_spacing));
    out.extend_from_slice(&abi_word_addr(&p.v4_key.hooks));
    // [5]: v4ZeroForOne
    out.extend_from_slice(&abi_word_bool(p.v4_zero_for_one));
    // [6]: v4AmountSpecified
    out.extend_from_slice(&abi_word_i256(
        p.v4_amount_specified_neg,
        p.v4_amount_specified_abs,
    ));
    // [7]: offset to v3Steps relative to tuple start = 10 * 32 = 320
    out.extend_from_slice(&abi_word_u64(320));
    // [8]: profitToken
    out.extend_from_slice(&abi_word_addr(&p.profit_token));
    // [9]: minProfit
    out.extend_from_slice(&abi_word_u256(p.min_profit));

    // Tail: v3Steps dynamic array
    out.extend_from_slice(&abi_word_u64(p.v3_steps.len() as u64));
    for step in &p.v3_steps {
        out.extend_from_slice(&abi_word_addr(&step.pool));
        out.extend_from_slice(&abi_word_bool(step.zero_for_one));
        out.extend_from_slice(&abi_word_u256(step.amount_in));
    }

    Ok(out)
}

fn u128_to_be_trimmed(v: u128) -> Vec<u8> {
    if v == 0 {
        return Vec::new();
    }
    let be = v.to_be_bytes();
    let first = be.iter().position(|&b| b != 0).unwrap_or(16);
    be[first..].to_vec()
}

fn rlp_encode_bytes(item: &[u8]) -> Vec<u8> {
    if item.len() == 1 && item[0] < 0x80 {
        return vec![item[0]];
    }
    let mut out = Vec::with_capacity(item.len() + 9);
    if item.len() <= 55 {
        out.push(0x80 + item.len() as u8);
    } else {
        let len_be = u128_to_be_trimmed(item.len() as u128);
        out.push(0xb7 + len_be.len() as u8);
        out.extend_from_slice(&len_be);
    }
    out.extend_from_slice(item);
    out
}

fn rlp_encode_u128(v: u128) -> Vec<u8> {
    rlp_encode_bytes(&u128_to_be_trimmed(v))
}

fn rlp_encode_list(encoded_items: &[Vec<u8>]) -> Vec<u8> {
    let payload_len: usize = encoded_items.iter().map(|v| v.len()).sum();
    let mut out = Vec::with_capacity(payload_len + 9);
    if payload_len <= 55 {
        out.push(0xc0 + payload_len as u8);
    } else {
        let len_be = u128_to_be_trimmed(payload_len as u128);
        out.push(0xf7 + len_be.len() as u8);
        out.extend_from_slice(&len_be);
    }
    for it in encoded_items {
        out.extend_from_slice(it);
    }
    out
}

/// Build and sign a canonical Base (`chainId = 8453`) Type-2 EIP-1559 raw transaction (`0x02 || rlp(...)`).
#[allow(clippy::too_many_arguments)]
pub fn build_signed_eip1559_tx(
    sk: &SigningKey,
    chain_id: u64,
    nonce: u64,
    max_priority_fee_wei: u128,
    max_fee_wei: u128,
    gas_limit: u64,
    to: [u8; 20],
    value_wei: u128,
    data: &[u8],
) -> Result<(Vec<u8>, [u8; 32]), String> {
    let mut fields = vec![
        rlp_encode_u128(chain_id as u128),
        rlp_encode_u128(nonce as u128),
        rlp_encode_u128(max_priority_fee_wei),
        rlp_encode_u128(max_fee_wei),
        rlp_encode_u128(gas_limit as u128),
        rlp_encode_bytes(&to),
        rlp_encode_u128(value_wei),
        rlp_encode_bytes(data),
        rlp_encode_list(&[]),
    ];
    let unsigned_rlp = rlp_encode_list(&fields);
    let mut preimage = Vec::with_capacity(1 + unsigned_rlp.len());
    preimage.push(0x02u8);
    preimage.extend_from_slice(&unsigned_rlp);

    let sighash = keccak256(&preimage);
    let (sig, recid) = sk
        .sign_prehash_recoverable(&sighash)
        .map_err(|e| format!("secp256k1 sign error: {e}"))?;
    let sig_bytes = sig.to_bytes();
    let r_trimmed = {
        let pos = sig_bytes[0..32].iter().position(|&b| b != 0).unwrap_or(32);
        &sig_bytes[pos..32]
    };
    let s_trimmed = {
        let pos = sig_bytes[32..64].iter().position(|&b| b != 0).unwrap_or(32);
        &sig_bytes[32 + pos..64]
    };
    let y_parity: u128 = if recid.is_y_odd() { 1 } else { 0 };

    fields.push(rlp_encode_u128(y_parity));
    fields.push(rlp_encode_bytes(r_trimmed));
    fields.push(rlp_encode_bytes(s_trimmed));

    let signed_rlp = rlp_encode_list(&fields);
    let mut raw = Vec::with_capacity(1 + signed_rlp.len());
    raw.push(0x02u8);
    raw.extend_from_slice(&signed_rlp);
    let tx_hash = keccak256(&raw);
    Ok((raw, tx_hash))
}

/// Hard-guarded Base Sequencer RPC client. Refuses any broadcast unless `allow_broadcast == true`.
pub struct SequencerClient {
    pub sequencer_rpc: String,
    pub allow_broadcast: bool,
    agent: ureq::Agent,
}

impl SequencerClient {
    pub fn new(sequencer_rpc: String, allow_broadcast: bool) -> Self {
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(std::time::Duration::from_secs(3))
            .timeout_read(std::time::Duration::from_secs(5))
            .build();
        Self {
            sequencer_rpc,
            allow_broadcast,
            agent,
        }
    }

    pub fn submit_raw_tx(&self, raw_tx: &[u8]) -> Result<String, String> {
        if !self.allow_broadcast {
            return Err("broadcast blocked: shadow mode active".to_string());
        }
        let hex_tx = format!("0x{}", hex::encode(raw_tx));
        let res = self
            .agent
            .post(&self.sequencer_rpc)
            .set("Content-Type", "application/json")
            .send_json(json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "eth_sendRawTransaction",
                "params": [hex_tx]
            }))
            .map_err(|e| format!("sequencer post failed: {e}"))?;
        let val: Value = res
            .into_json()
            .map_err(|e| format!("sequencer json failed: {e}"))?;
        if let Some(err) = val.get("error") {
            return Err(format!("sequencer rejected tx: {err}"));
        }
        val["result"]
            .as_str()
            .map(|s| s.to_string())
            .ok_or_else(|| "sequencer missing tx hash".to_string())
    }
}

// ---------------------------------------------------------------------------
// Shadow Evaluator: Halal Filtering + Exact SwapMath + BnB Screen + Gas Model
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Serialize)]
pub struct TickEvaluationReport {
    pub tick_idx: u64,
    pub block_number: u64,
    pub feed_mode: String,
    pub ws_head_received: bool,
    pub base_fee_gwei: f64,
    pub eth_usd_est: f64,
    pub pools_live: usize,
    pub halal_pools_passed: usize,
    pub halal_pools_rejected: usize,
    pub cycles_evaluated: usize,
    pub solve_latency_us: f64,
    pub bnb_gross_usd: f64,
    pub best_cycle_desc: String,
    pub best_amount_in_raw: String,
    pub best_gross_usd: f64,
    pub gas_cost_usd: f64,
    pub net_surplus_usd: f64,
    pub halal_status: String,
    pub tx_broadcast: bool,
    pub preview_calldata_len: usize,
}

fn estimate_eth_usd(pools: &[PoolQuoteState]) -> f64 {
    for p in pools {
        if p.token0.eq_ignore_ascii_case(BASE_ADDR_WETH)
            && p.token1.eq_ignore_ascii_case(BASE_ADDR_USDC)
        {
            let px = sqrt_price_x96_to_price_t1_per_t0(p.sqrt_price_x96, p.dec0, p.dec1);
            if px.is_finite() && px > 100.0 && px < 100_000.0 {
                return px;
            }
        }
    }
    1_556.0
}

fn raw_to_usd(token_addr: &str, raw_amt: U256, eth_usd: f64) -> f64 {
    let dec = token_decimals(token_addr).unwrap_or(18);
    let u128_val: u128 = u128::try_from(raw_amt).unwrap_or(u128::MAX);
    let units = (u128_val as f64) / 10f64.powi(dec as i32);
    if token_addr.eq_ignore_ascii_case(BASE_ADDR_WETH) {
        units * eth_usd
    } else if token_addr.eq_ignore_ascii_case(BASE_ADDR_USDC) {
        units
    } else {
        units
    }
}

fn discover_halal_2hop_and_3hop_cycles(pools: &[PoolQuoteState]) -> Vec<Vec<CycleLeg>> {
    let mut cycles: Vec<Vec<CycleLeg>> = Vec::new();
    let n = pools.len();

    // 2-hop cycles starting in WETH or USDC
    for i in 0..n {
        for j in 0..n {
            if i == j {
                continue;
            }
            let pi = &pools[i];
            let pj = &pools[j];
            for &z0 in &[true, false] {
                let start_tok = if z0 { &pi.token0 } else { &pi.token1 };
                if !start_tok.eq_ignore_ascii_case(BASE_ADDR_WETH)
                    && !start_tok.eq_ignore_ascii_case(BASE_ADDR_USDC)
                {
                    continue;
                }
                let mid_tok = if z0 { &pi.token1 } else { &pi.token0 };
                for &z1 in &[true, false] {
                    let j_in = if z1 { &pj.token0 } else { &pj.token1 };
                    let j_out = if z1 { &pj.token1 } else { &pj.token0 };
                    if mid_tok.eq_ignore_ascii_case(j_in)
                        && j_out.eq_ignore_ascii_case(start_tok)
                    {
                        cycles.push(vec![
                            CycleLeg {
                                pool_idx: i,
                                zero_for_one: z0,
                            },
                            CycleLeg {
                                pool_idx: j,
                                zero_for_one: z1,
                            },
                        ]);
                    }
                }
            }
        }
    }

    // 3-hop cycles starting in WETH or USDC
    for i in 0..n {
        let pi = &pools[i];
        for &z0 in &[true, false] {
            let start_tok = if z0 { &pi.token0 } else { &pi.token1 };
            if !start_tok.eq_ignore_ascii_case(BASE_ADDR_WETH)
                && !start_tok.eq_ignore_ascii_case(BASE_ADDR_USDC)
            {
                continue;
            }
            let t1 = if z0 { &pi.token1 } else { &pi.token0 };
            if t1.eq_ignore_ascii_case(start_tok) {
                continue;
            }
            for j in 0..n {
                if j == i {
                    continue;
                }
                let pj = &pools[j];
                for &z1 in &[true, false] {
                    let j_in = if z1 { &pj.token0 } else { &pj.token1 };
                    let t2 = if z1 { &pj.token1 } else { &pj.token0 };
                    if !t1.eq_ignore_ascii_case(j_in) || t2.eq_ignore_ascii_case(start_tok) {
                        continue;
                    }
                    for k in 0..n {
                        if k == i || k == j {
                            continue;
                        }
                        let pk = &pools[k];
                        for &z2 in &[true, false] {
                            let k_in = if z2 { &pk.token0 } else { &pk.token1 };
                            let k_out = if z2 { &pk.token1 } else { &pk.token0 };
                            if t2.eq_ignore_ascii_case(k_in)
                                && k_out.eq_ignore_ascii_case(start_tok)
                            {
                                cycles.push(vec![
                                    CycleLeg {
                                        pool_idx: i,
                                        zero_for_one: z0,
                                    },
                                    CycleLeg {
                                        pool_idx: j,
                                        zero_for_one: z1,
                                    },
                                    CycleLeg {
                                        pool_idx: k,
                                        zero_for_one: z2,
                                    },
                                ]);
                            }
                        }
                    }
                }
            }
        }
    }

    cycles
}

fn eval_bnb_screen(pools: &[PoolQuoteState], eth_usd: f64, base_tx_gas_usd: f64) -> f64 {
    let mut by_pair: HashMap<String, Vec<(usize, f64, f64, f64)>> = HashMap::new();
    for (idx, p) in pools.iter().enumerate() {
        let s0 = token_symbol(&p.token0).unwrap_or("TOK0");
        let s1 = token_symbol(&p.token1).unwrap_or("TOK1");
        let pair_key = if s0 < s1 {
            format!("{s0}/{s1}")
        } else {
            format!("{s1}/{s0}")
        };
        let mut px = sqrt_price_x96_to_price_t1_per_t0(p.sqrt_price_x96, p.dec0, p.dec1);
        if s0 >= s1 && px > 0.0 {
            px = 1.0 / px;
        }
        if !px.is_finite() || px <= 0.0 {
            continue;
        }
        let depth_usd = ((p.liquidity as f64) / 1e12).clamp(1_000.0, 10_000_000.0)
            * if p.token0.eq_ignore_ascii_case(BASE_ADDR_WETH) {
                eth_usd / 1500.0
            } else {
                1.0
            };
        let fee_frac = (p.fee_pips as f64) / 1_000_000.0;
        by_pair
            .entry(pair_key)
            .or_default()
            .push((idx, px, fee_frac, depth_usd));
    }

    let mut best = 0.0f64;
    for (_pair, mut list) in by_pair {
        if list.len() < 2 {
            continue;
        }
        list.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
        let back = list[0];
        let mut specs = Vec::new();
        for f in list.iter().skip(1) {
            let rel_rate = back.1 / f.1;
            if rel_rate * (1.0 - f.2) * (1.0 - back.2) <= 1.0 {
                continue;
            }
            let x_max = (f.3 * 0.02).min(50_000.0).max(50.0);
            specs.push(PoolSpec {
                kind: 1,
                base_rate: rel_rate,
                depth_l: f.3,
                fee_low: f.2,
                fee_high: f.2,
                x_max,
                gas_usd: base_tx_gas_usd * 0.35,
                kinks: [x_max, 0.0],
                extra: [0.0; 6],
            });
        }
        if !specs.is_empty() {
            let (gross, _) = solve_multi_venue_with_bnb(
                &specs,
                1.0 - back.2,
                back.3.min(50_000.0).max(500.0),
                base_tx_gas_usd,
            );
            if gross > best {
                best = gross;
            }
        }
    }
    best
}

pub fn evaluate_tick_shadow(tick: &BaseFeedTick) -> TickEvaluationReport {
    let t0 = Instant::now();
    let eth_usd = estimate_eth_usd(&tick.pools);
    let base_fee_gwei = (tick.base_fee_wei as f64) / 1e9;
    let priority_wei = 1_000_000u128; // 0.001 gwei Base Denim typical tip
    let base_tx_gas_usd = (((tick.base_fee_wei + priority_wei) as f64) * 240_000.0 / 1e18)
        * eth_usd
        + BASE_L1_DA_FEE_USD;

    // Gate-5 Halal validation on every pool before evaluation
    let mut halal_pools: Vec<PoolQuoteState> = Vec::with_capacity(tick.pools.len());
    let mut rejected = 0usize;
    for p in &tick.pools {
        if is_halal_cycle(&[&p.token0, &p.token1]).is_ok() {
            halal_pools.push(p.clone());
        } else {
            rejected += 1;
        }
    }

    let bnb_gross_usd = eval_bnb_screen(&halal_pools, eth_usd, base_tx_gas_usd);
    let cycles = discover_halal_2hop_and_3hop_cycles(&halal_pools);

    let mut best_gross_usd = 0.0f64;
    let mut best_gas_usd = base_tx_gas_usd;
    let mut best_desc = String::from("none");
    let mut best_amt_in = U256::ZERO;
    let mut best_legs_opt: Option<(Vec<CycleLeg>, String, U256)> = None;

    for legs in &cycles {
        let p0 = &halal_pools[legs[0].pool_idx];
        let start_tok = if legs[0].zero_for_one {
            &p0.token0
        } else {
            &p0.token1
        };
        let (min_in, max_in) = if start_tok.eq_ignore_ascii_case(BASE_ADDR_WETH) {
            (
                U256::from(5_000_000_000_000_000u128),     // 0.005 WETH
                U256::from(5_000_000_000_000_000_000u128), // 5.0 WETH
            )
        } else {
            (
                U256::from(10_000_000u128),    // 10 USDC
                U256::from(25_000_000_000u128), // 25,000 USDC
            )
        };

        if let Ok(ev) = optimize_cycle_exact_in(&halal_pools, legs, min_in, max_in, Some(25)) {
            if !ev.gross_profit.is_zero() {
                let gross_usd = raw_to_usd(start_tok, ev.gross_profit, eth_usd);
                if gross_usd > best_gross_usd {
                    let gas_units = if legs.len() == 2 { 220_000.0 } else { 290_000.0 };
                    let gas_usd = (((tick.base_fee_wei + priority_wei) as f64) * gas_units / 1e18)
                        * eth_usd
                        + BASE_L1_DA_FEE_USD;
                    best_gross_usd = gross_usd;
                    best_gas_usd = gas_usd;
                    best_amt_in = ev.amount_in;
                    best_desc = legs
                        .iter()
                        .map(|l| {
                            let lp = &halal_pools[l.pool_idx];
                            format!(
                                "{}({})",
                                lp.label,
                                if l.zero_for_one { "0->1" } else { "1->0" }
                            )
                        })
                        .collect::<Vec<_>>()
                        .join(" -> ");
                    best_legs_opt = Some((legs.clone(), start_tok.clone(), ev.gross_profit));
                }
            }
        }
    }

    let net_surplus_usd = best_gross_usd - best_gas_usd;
    let mut preview_calldata_len = 0usize;
    if net_surplus_usd > 0.0 {
        if let Some((legs, start_tok, profit_raw)) = best_legs_opt {
            let p0 = &halal_pools[legs[0].pool_idx];
            if let (Some(c0), Some(c1), Some(pt), Some(hooks)) = (
                parse_eth_address(&p0.token0),
                parse_eth_address(&p0.token1),
                parse_eth_address(&start_tok),
                parse_eth_address(&p0.hooks),
            ) {
                let v3_steps: Vec<V3SwapStepParam> = legs
                    .iter()
                    .skip(1)
                    .filter_map(|l| {
                        parse_eth_address(&halal_pools[l.pool_idx].address).map(|pool_addr| {
                            V3SwapStepParam {
                                pool: pool_addr,
                                zero_for_one: l.zero_for_one,
                                amount_in: U256::ZERO, // contract uses full acquired balance
                            }
                        })
                    })
                    .collect();
                let param = V4UnlockCycleParam {
                    v4_key: PoolKeyParam {
                        currency0: c0,
                        currency1: c1,
                        fee: p0.fee_pips,
                        tick_spacing: p0.tick_spacing,
                        hooks,
                    },
                    v4_zero_for_one: legs[0].zero_for_one,
                    v4_amount_specified_neg: true,
                    v4_amount_specified_abs: best_amt_in,
                    v3_steps,
                    profit_token: pt,
                    min_profit: profit_raw / U256::from(2u8),
                };
                if let Ok(cd) = encode_execute_v4_unlock_atomic_cycle(&param) {
                    preview_calldata_len = cd.len();
                }
            }
        }
    }

    TickEvaluationReport {
        tick_idx: tick.tick_idx,
        block_number: tick.block_number,
        feed_mode: tick.mode.as_str().to_string(),
        ws_head_received: tick.ws_head_received,
        base_fee_gwei,
        eth_usd_est: eth_usd,
        pools_live: tick.pools.len(),
        halal_pools_passed: halal_pools.len(),
        halal_pools_rejected: rejected,
        cycles_evaluated: cycles.len(),
        solve_latency_us: t0.elapsed().as_secs_f64() * 1e6,
        bnb_gross_usd,
        best_cycle_desc: best_desc,
        best_amount_in_raw: best_amt_in.to_string(),
        best_gross_usd,
        gas_cost_usd: best_gas_usd,
        net_surplus_usd,
        halal_status: if rejected == 0 {
            "PASS_100PCT_PURE_SPOT".to_string()
        } else {
            format!("FILTERED_{rejected}_NON_HALAL")
        },
        tx_broadcast: false,
        preview_calldata_len,
    }
}
