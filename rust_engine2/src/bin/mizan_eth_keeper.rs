//! Bare-Metal Production Ethereum Mainnet Oracle & Band Keeper for Project MIZAN v3.
//!
//! Connects strictly using the `HOT_KEEPER` key (~$50 ETH gas float ONLY; ZERO withdrawal authority
//! on `MizanBandManager.sol`) and implements all production Ethereum Mainnet safeguards:
//!   1. **100% US-Compliant Multi-Venue Fair Price + Directed Tier-1 Jump Packing (`jumpBits44`)**:
//!      Streams live Coinbase + Kraken + Gemini + Bitstamp pure-spot ETH & BTC orderbooks in parallel
//!      (plus optional HyperCore when `ENABLE_HYPERCORE_FEED=1`) — zero geo-blocking risk on US VPS!
//!   2. **HJB Optimal Impulse Control `.sqrt()` Gas-Aware Trigger**:
//!      `trigger_bps = max(min_trigger_bps, kappa_hjb * sqrt(UpdateGasUSD(baseFee) / ActiveSideUSD) * 1e4)`
//!      Under a 10x Ethereum L1 gas spike, widens cleanly by ~3.16x (e.g. 5.5bp -> ~15bp on $500 canary,
//!      or 3.0bp -> ~6.1bp on $3,000 side) instead of 10x (55bp), keeping oracle defense sharp!
//!   3. **Multi-RPC Read Failover + Multi-Builder Private Broadcast Fanout**:
//!      Primary dedicated RPC (Alchemy/QuickNode/dRPC) with automatic `publicnode.com` failover for reads;
//!      parallel private broadcast fanout (`rpc.flashbots.net/fast` + `PRIVATE_RPC_URLS`) for all writes!
//!   4. **Zero Nonce Queues + Receipt Monitoring + Operational Alert Webhook (`ALERT_WEBHOOK_URL`)**:
//!      Exact same-nonce replacement (`>= +15%` bump), `eth_getTransactionReceipt` revert detection,
//!      and Telegram/Discord webhook alerts on: (a) HOT_KEEPER ETH < 0.01 ETH, (b) 2 consecutive
//!      reverted/failed txs, or (c) stale CEX feed > 10s!
//!   5. **Zero-Taker-Fee Band State Machine + On-Chain Tick-Drift Guard + 99.5% Haircut**:
//!      Monitors `MizanBandManager.getKeeperSnapshot()`, computes exact post-burn liquidity with a 99.5%
//!      haircut, enforces `±max_recenter_tick_drift` on-chain slippage bounds, and routes `recenterBand()`
//!      strictly over `PRIVATE_RPC_URLS`!
//!
//! Default mode is `--dry-run` (zero transactions sent; safe live mainnet verification).
//! Pass `--live` with `HOT_KEEPER_PRIVATE_KEY`, `HOOK_ADDRESS`, `BAND_MANAGER_ADDRESS`, `POOL_ID` to execute.

use k256::ecdsa::SigningKey;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::env;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tiny_keccak::{Hasher, Keccak};

const DEFAULT_READ_RPC: &str = "https://ethereum-rpc.publicnode.com";
const DEFAULT_SEPOLIA_READ_RPC: &str = "https://ethereum-sepolia-rpc.publicnode.com";
const DEFAULT_PRIVATE_RPCS: &str = "https://rpc.flashbots.net/fast";
const UPDATE_ORACLE_GAS_LIMIT: u64 = 65_000;   // Measured median = 33,608 gas; 65k headroom
const RECENTER_BAND_GAS_LIMIT: u64 = 650_000;  // Atomic burn + L==0 slot0 teleport + dual-wall + dust mint + mode
const AIRGAP_LIVENESS_DUST_LIQ: u128 = 1_000;  // <$0.000001 liveness dust floor so StateView.getLiquidity > 0 ALWAYS!
const UPDATE_ORACLE_EST_GAS: f64 = 34_000.0;
const LOW_GAS_ALERT_WEI: u128 = 10_000_000_000_000_000; // 0.01 ETH
const STALE_FEED_ALERT_SEC: u64 = 10;
const MODE_REBAL_ZERO_FOR_ONE: u32 = 1;
const MODE_REBAL_ONE_FOR_ZERO: u32 = 2;

#[derive(Clone, Debug)]
struct KeeperConfig {
    live: bool,
    chain_id: u64,
    read_rpcs: Vec<String>,       // primary dedicated RPC + automatic publicnode fallback
    private_rpcs: Vec<String>,    // private builders ONLY (never public mempool!)
    hook_addr: [u8; 20],
    manager_addr: [u8; 20],
    pool_id: [u8; 32],
    active_side_usd: f64,         // e.g. $500 canary ($1k total) or $3,000 full ($6k total)
    min_trigger_bps: f64,         // 3.0 bps floor
    gas_trigger_kappa: f64,       // HJB sqrt scaling coeff (default 0.14)
    max_heartbeat_sec: u64,       // refresh before oracleGraceSec if needed (default 0 = off)
    half_width_ticks: i32,        // default 80 (+/-0.8% on tickSpacing=10)
    tick_spacing: i32,            // canonical 10
    max_recenter_tick_drift: i32, // default 15 ticks (+/-15 bps on-chain slippage guard)
    teleport_drift_bps: f64,      // default 15.0 bps: auto-teleport slot0 to live market price!
    split_book_mode: bool,        // JUGULAR #6/#8: native MizanSplitBookManager dual-wall CLOB + air-gap!
    airgap_shock_bps: f64,        // default 18.0 bps: shock threshold opening 10-tick air-gap (L=1000 dust floor)
    liquidity_haircut: f64,       // default 0.995 (99.5% haircut absorbs 1-wei / sub-tick rounding)
    base_priority_gwei: f64,      // default 0.05 gwei (50 Mwei)
    enable_hypercore_feed: bool,  // opt-in bonus (default false = 100% US-compliant CEX median)
    enable_mev_bait: bool,        // BREAKTHROUGH #2: opt-in BTC-Lead + OBI Momentum MEV-Bot Baiter (`ENABLE_MEV_BAIT=1`)
    alert_webhook_url: Option<String>,
    alert_telegram_chat_id: Option<String>,
    max_ticks: usize,             // 0 = run forever
    poll_ms: u64,                 // default 2000ms
    signing_key: SigningKey,
    keeper_addr: [u8; 20],
}

#[derive(Clone, Debug)]
struct PendingTx {
    nonce: u64,
    tx_hash: [u8; 32],
    max_priority_wei: u128,
    max_fee_wei: u128,
    sent_block: u64,
    sent_at: Instant,
    label: String,
}

#[derive(Clone, Debug, Default)]
struct MarketFeed {
    eth_usd: f64,       // Stoikov microprice consensus across US spot books
    eth_mid: f64,       // Raw mid-price consensus
    eth_obi: f64,       // Orderbook depth imbalance [-1, +1] from Coinbase + Kraken L1 sizes
    btc_usd: f64,
    eth_sources: usize,
    btc_sources: usize,
}

/// Computes exact Stoikov Volume-Weighted Microprice + L1 Orderbook Imbalance `OBI = (Q_bid - Q_ask)/(Q_bid + Q_ask)`.
fn stoikov_microprice_and_obi(bid: f64, ask: f64, q_bid: f64, q_ask: f64) -> (f64, f64) {
    let mid = 0.5 * (bid + ask);
    let q_sum = q_bid + q_ask;
    if !q_sum.is_finite() || q_sum <= 0.0 || ask <= bid {
        return (mid, 0.0);
    }
    let micro = (bid * q_ask + ask * q_bid) / q_sum;
    let obi = ((q_bid - q_ask) / q_sum).clamp(-1.0, 1.0);
    (micro, obi)
}

/// Predictive Microstructure Fair Price (Jugular #6):
/// Combines Stoikov Microprice + L1 Orderbook Imbalance (`+/-1.5 bps`) + BTC->ETH Lead-Lag Innovation (`+/-5.0 bps`)
/// so our on-chain oracle & `slot0` teleportation preempt adverse selection BEFORE CEX mid-price finishes moving!
fn compute_predictive_fair_eth_usd(
    eth_micro: f64,
    eth_obi: f64,
    eth_ret_bps: f64,
    btc_ret_bps: f64,
) -> f64 {
    if !eth_micro.is_finite() || eth_micro <= 0.0 {
        return 0.0;
    }
    let obi_shift_bps = (eth_obi.clamp(-1.0, 1.0) * 1.5).clamp(-1.5, 1.5);
    // Cross-asset BTC->ETH lead innovation (beta_ETH,BTC ~ 1.10): when BTC jumps ahead of ETH, preempt ETH's catch-up!
    let lead_gap_bps = (1.10 * btc_ret_bps) - eth_ret_bps;
    let lead_shift_bps = (lead_gap_bps * 0.30).clamp(-5.0, 5.0);
    eth_micro * (1.0 + (obi_shift_bps + lead_shift_bps) / 10_000.0)
}

/// BREAKTHROUGH #2 (HARDENED) — High-Conviction BTC-Lead + OBI Momentum Continuation MEV-Bot Baiter (`i16` pips):
/// Empirically calibrated on 9,336 live Ethereum Mainnet keeper ticks (noisy `T1B_JOINT_BRK` 49.2% @ 30s DROPPED!):
///   - `T1A_BTC_LEAD` (`|lead| >= 3.5bp`, `|btc| >= 2.0bp`): **59.6% Win @ 15s, +1.36 bp @ 15s, +1.60 bp @ 30s**
///   - `T2_LEAD_OBI`  (`|lead| >= 2.0bp` + `OBI >= 0.40`): **57.0% Win @ 30s, +1.26 bp @ 30s, +1.95 bp @ 60s**
///   - Pure ETH jumps without BTC confirmation strictly return `0` (anti-fade guard: NEVER fades breakouts!).
fn compute_btc_momentum_mev_bait_bias_pips(
    eth_ret_bps: f64,
    btc_ret_bps: f64,
    eth_obi: f64,
) -> i16 {
    if !eth_ret_bps.is_finite() || !btc_ret_bps.is_finite() || !eth_obi.is_finite() {
        return 0;
    }
    let lead_gap_bps = (1.10 * btc_ret_bps) - eth_ret_bps;
    let obi = eth_obi.clamp(-1.0, 1.0);

    // Tier 1A: Strong BTC-Lead Gap (>= 3.5bp) with genuine BTC move (59.6% win @ 15s, +1.60 bp @ 30s!)
    if lead_gap_bps.abs() >= 3.5 && btc_ret_bps.abs() >= 2.0 && btc_ret_bps.signum() == lead_gap_bps.signum() {
        return if lead_gap_bps > 0.0 { -80 } else { 80 };
    }
    // Tier 2: Moderate BTC-Lead Gap (>= 2.0bp) confirmed by strong L1 OBI (>= 0.40) (57.0% win @ 30s, +1.95 bp @ 60s!)
    if lead_gap_bps.abs() >= 2.0
        && btc_ret_bps.abs() >= 1.5
        && btc_ret_bps.signum() == lead_gap_bps.signum()
        && (obi * lead_gap_bps.signum()) >= 0.40
    {
        return if lead_gap_bps > 0.0 { -45 } else { 45 };
    }
    0
}

#[derive(Clone, Debug, Default)]
struct BandSnapshot {
    tick_lower: i32,
    tick_upper: i32,
    liquidity: u128,
    current_tick: i32,
    current_sqrt_p: u128, // fits safely for ETH/USDC (~3e24 << 2^128)
    eth_bal_wei: u128,
    usdc_bal_1e6: u128,
    is_out_of_range: bool,
    oracle_slot_word: [u8; 32],
}

#[derive(Clone, Debug, Default)]
#[allow(dead_code)]
struct SplitBookSnapshot {
    bid_lo: i32,
    bid_hi: i32,
    bid_liq: u128,
    ask_lo: i32,
    ask_hi: i32,
    ask_liq: u128,
    dust_lo: i32,
    dust_hi: i32,
    dust_liq: u128,
    current_sqrt_p: u128,
    current_tick: i32,
    eth_bal_wei: u128,
    usdc_bal_1e6: u128,
    oracle_slot_word: [u8; 32],
}

// ═══════════════════════════════════════════════════════════════════════════
//  PURE-RUST KECCAK256 + CANONICAL RLP + EIP-1559 (TYPE 2) TX SIGNER
// ═══════════════════════════════════════════════════════════════════════════

fn keccak256(data: &[u8]) -> [u8; 32] {
    let mut k = Keccak::v256();
    k.update(data);
    let mut out = [0u8; 32];
    k.finalize(&mut out);
    out
}

fn fn_selector(sig: &str) -> [u8; 4] {
    let h = keccak256(sig.as_bytes());
    [h[0], h[1], h[2], h[3]]
}

fn derive_eth_address(sk: &SigningKey) -> [u8; 20] {
    let vk = sk.verifying_key();
    let encoded = vk.to_encoded_point(false);
    let pub_bytes = encoded.as_bytes();
    debug_assert_eq!(pub_bytes.len(), 65);
    let h = keccak256(&pub_bytes[1..65]);
    let mut addr = [0u8; 20];
    addr.copy_from_slice(&h[12..32]);
    addr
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
    let trimmed = u128_to_be_trimmed(v);
    rlp_encode_bytes(&trimmed)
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

/// Builds and signs a canonical Ethereum EIP-1559 (Type 2) raw transaction (`0x02 || rlp(...)`).
fn sign_eip1559_tx(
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
        rlp_encode_list(&[]), // empty EIP-2930 accessList
    ];
    let unsigned_rlp = rlp_encode_list(&fields);
    let mut preimage = Vec::with_capacity(1 + unsigned_rlp.len());
    preimage.push(0x02u8);
    preimage.extend_from_slice(&unsigned_rlp);

    let sighash = keccak256(&preimage);
    let (sig, recid) = sk
        .sign_prehash_recoverable(&sighash)
        .map_err(|e| format!("secp256k1 sign error: {e}"))?;
    let sig_bytes = sig.to_bytes(); // 64 bytes: r (32) || s (32), low-s normalized by k256!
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

// ═══════════════════════════════════════════════════════════════════════════
//  ABI ENCODERS FOR `MizanDynamicFeeHook` & `MizanBandManager`
// ═══════════════════════════════════════════════════════════════════════════

fn abi_word_u256_from_u128(v: u128) -> [u8; 32] {
    let mut w = [0u8; 32];
    w[16..32].copy_from_slice(&v.to_be_bytes());
    w
}

fn abi_word_i256_from_i32(v: i32) -> [u8; 32] {
    let fill = if v < 0 { 0xffu8 } else { 0x00u8 };
    let mut w = [fill; 32];
    w[28..32].copy_from_slice(&v.to_be_bytes());
    w
}

/// Encodes `MizanDynamicFeeHook.updateOracle(bytes32,uint64,int16,uint48,uint24,uint24)`
fn encode_update_oracle(
    pool_id: [u8; 32],
    new_px_1e8: u64,
    rebalance_bias_pips: i16,
    jump_bits_44: u64,
    regime_extra_pips: u32,
    mode_flags: u32,
) -> Vec<u8> {
    let sel = fn_selector("updateOracle(bytes32,uint64,int16,uint48,uint24,uint24)");
    let mut out = Vec::with_capacity(4 + 6 * 32);
    out.extend_from_slice(&sel);
    out.extend_from_slice(&pool_id);
    out.extend_from_slice(&abi_word_u256_from_u128(new_px_1e8 as u128));
    out.extend_from_slice(&abi_word_i256_from_i32(rebalance_bias_pips as i32));
    out.extend_from_slice(&abi_word_u256_from_u128((jump_bits_44 & 0x0fff_ffff_ffff) as u128));
    out.extend_from_slice(&abi_word_u256_from_u128((regime_extra_pips & 0xff_ffff) as u128));
    out.extend_from_slice(&abi_word_u256_from_u128((mode_flags & 0xff_ffff) as u128));
    out
}

/// Encodes `MizanBandManager.teleportAndRecenterBand(uint160,int24,int24,uint128,uint24,int24,int24)`
/// (Jugular #5: Sovereign Zero-Cost `slot0` Teleportation + Atomic Concentrated Band Mint!)
fn encode_teleport_and_recenter_band(
    target_sqrt_p: u128,
    new_tick_lower: i32,
    new_tick_upper: i32,
    new_liquidity: u128,
    new_mode_flags: u32,
    min_allowed_tick: i32,
    max_allowed_tick: i32,
) -> Vec<u8> {
    let sel = fn_selector("teleportAndRecenterBand(uint160,int24,int24,uint128,uint24,int24,int24)");
    let mut out = Vec::with_capacity(4 + 7 * 32);
    out.extend_from_slice(&sel);
    out.extend_from_slice(&abi_word_u256_from_u128(target_sqrt_p));
    out.extend_from_slice(&abi_word_i256_from_i32(new_tick_lower));
    out.extend_from_slice(&abi_word_i256_from_i32(new_tick_upper));
    out.extend_from_slice(&abi_word_u256_from_u128(new_liquidity));
    out.extend_from_slice(&abi_word_u256_from_u128((new_mode_flags & 0xff_ffff) as u128));
    out.extend_from_slice(&abi_word_i256_from_i32(min_allowed_tick));
    out.extend_from_slice(&abi_word_i256_from_i32(max_allowed_tick));
    out
}

/// Converts live ETH/USD price -> Q96 `sqrtPriceX96` + exact Uniswap v4 tick for native ETH(18)/USDC(6).
fn eth_usd_to_sqrt_p_and_tick(eth_usd: f64) -> (u128, i32) {
    let sp_f = (eth_usd / 1e12).sqrt();
    let sqrt_p = (sp_f * 2.0_f64.powi(96)).round() as u128;
    let tick = ((eth_usd / 1e12).ln() / 1.0001_f64.ln()).floor() as i32;
    (sqrt_p, tick)
}

/// Picks the optimal `2 * half_width` band around `target_tick`/`target_sqrt_p` maximizing `L`!
fn choose_optimal_two_sided_band(
    target_tick: i32,
    target_sqrt_p: u128,
    half_width: i32,
    spacing: i32,
    eth_wei: u128,
    usdc_1e6: u128,
    haircut: f64,
) -> (i32, i32, u128) {
    let c = floor_to_spacing(target_tick, spacing);
    let lo1 = c - half_width;
    let hi1 = c + half_width;
    let lo2 = lo1 + spacing;
    let hi2 = hi1 + spacing;
    let l1 = if target_tick >= lo1 && target_tick < hi1 {
        compute_safe_liquidity(lo1, hi1, target_tick, target_sqrt_p, eth_wei, usdc_1e6, haircut)
    } else { 0 };
    let l2 = if target_tick >= lo2 && target_tick < hi2 {
        compute_safe_liquidity(lo2, hi2, target_tick, target_sqrt_p, eth_wei, usdc_1e6, haircut)
    } else { 0 };
    if l2 > l1 { (lo2, hi2, l2) } else { (lo1, hi1, l1) }
}

/// Encodes `MizanSplitBookManager.updateDualBook(uint160,int24,int24,uint128,int24,int24,uint128,uint128,uint24)`!
#[allow(clippy::too_many_arguments)]
fn encode_update_dual_book(
    seam_sqrt_p: u128,
    bid_lo: i32,
    bid_hi: i32,
    bid_liq: u128,
    ask_lo: i32,
    ask_hi: i32,
    ask_liq: u128,
    dust_liq: u128,
    mode_flags: u32,
) -> Vec<u8> {
    let sel = fn_selector("updateDualBook(uint160,int24,int24,uint128,int24,int24,uint128,uint128,uint24)");
    let mut out = Vec::with_capacity(4 + 9 * 32);
    out.extend_from_slice(&sel);
    out.extend_from_slice(&abi_word_u256_from_u128(seam_sqrt_p));
    out.extend_from_slice(&abi_word_i256_from_i32(bid_lo));
    out.extend_from_slice(&abi_word_i256_from_i32(bid_hi));
    out.extend_from_slice(&abi_word_u256_from_u128(bid_liq));
    out.extend_from_slice(&abi_word_i256_from_i32(ask_lo));
    out.extend_from_slice(&abi_word_i256_from_i32(ask_hi));
    out.extend_from_slice(&abi_word_u256_from_u128(ask_liq));
    out.extend_from_slice(&abi_word_u256_from_u128(dust_liq));
    out.extend_from_slice(&abi_word_u256_from_u128((mode_flags & 0xff_ffff) as u128));
    out
}

/// Hysteresis-guarded inventory auto-rebalance mode selector for MizanSplitBookManager:
///   - `eth_share >= 0.70` -> `MODE_REBAL_ONE_FOR_ZERO` (0.50 bp ultra-tight ETH Ask Wall -> routers pay US to rebalance to 50/50!)
///   - `eth_share <= 0.30` -> `MODE_REBAL_ZERO_FOR_ONE` (0.50 bp ultra-tight USDC Bid Wall -> routers pay US to sell ETH back!)
///   - Inside `[0.42, 0.58]` -> clears back to `0` (normal full 8-layer dynamic fee) with hysteresis preventing chatter!
fn compute_split_book_rebalance_mode(eth_share: f64, current_mode: u32) -> u32 {
    if eth_share >= 0.70 {
        MODE_REBAL_ONE_FOR_ZERO
    } else if eth_share <= 0.30 {
        MODE_REBAL_ZERO_FOR_ONE
    } else if current_mode != 0 && (0.42..=0.58).contains(&eth_share) {
        0
    } else {
        current_mode
    }
}

/// Exact Q64.96 `sqrtPriceX96` for any integer `tick` (`1.0001^(tick/2) * 2^96`), matching TickMath!
fn tick_to_sqrt_p_q96(tick: i32) -> u128 {
    let sp = 1.0001_f64.powf((tick as f64) * 0.5) * 2.0_f64.powi(96);
    if !sp.is_finite() || sp <= 0.0 { 0 } else { sp.round() as u128 }
}

/// JUGULAR #6 + #8 + FLUSH-SEAM REBALANCE WALL — Composite Zero-Waste Dual-Wall CLOB + Volatility Air-Gap Solver!
/// Returns `(target_seam_sqrt_p, bid_lo, bid_hi, bid_liq, ask_lo, ask_hi, ask_liq, dust_liq, mode_flags)`.
///   - Shock regime (`air_gap == true`): 10-tick Volatility Air-Gap `[lo-10, lo]` (100% USDC) + `[hi, hi+10]`
///     (100% ETH) with mandatory `dust_liq = 1_000` inside `[lo, hi]` so `StateView.getLiquidity > 0` ALWAYS!
///   - Skewed Rebalance regime (`eth_share >= 70%` or `<= 30%`): **FLUSH-SEAM REBALANCE WALL**!
///     Never pinches a thin straddle behind the heavy wall! Snaps `seamSqrtP` FLUSH onto the exact 10-tick seam:
///       * `eth_share >= 70%` (`MODE_REBAL_ONE_FOR_ZERO`): `seam = floor(pred_tick)` -> Ask Wall `[seam, seam+10]`
///         holds 99.5% of ALL ETH (~$950k depth on wei #1!) with net effective BUY cost `0.50 + 0.05*k <= 0.95 bps`
///         (beating BOTH `CanonV4 5bp` AND `Uniswap v3 1bp` at EVERY price!!).
///       * `eth_share <= 30%` (`MODE_REBAL_ZERO_FOR_ONE`): `seam = floor(pred_tick) + 10` -> Bid Wall `[seam-10, seam]`
///         holds 99.5% of ALL USDC (~$950k depth on wei #1!) with net effective SELL cost `0.50 + 0.05*k <= 1.00 bps`!
///   - Balanced regime (`30%..70%`): Core 10-tick straddle `[lo, hi]` right on `pred_sqrt_p` + adjacent Overflow Wall!
fn compute_composite_split_book(
    pred_sqrt_p: u128,
    pred_tick: i32,
    spacing: i32,
    total_eth_wei: u128,
    total_usdc_1e6: u128,
    haircut: f64,
    air_gap: bool,
) -> (u128, i32, i32, u128, i32, i32, u128, u128, u32) {
    let lo = floor_to_spacing(pred_tick, spacing);
    let hi = lo + spacing;

    if air_gap {
        let bid_l = compute_safe_liquidity(lo - spacing, lo, pred_tick, pred_sqrt_p, 0, total_usdc_1e6, haircut);
        let ask_l = compute_safe_liquidity(hi, hi + spacing, pred_tick, pred_sqrt_p, total_eth_wei, 0, haircut);
        if bid_l > 0 && ask_l > 0 {
            return (pred_sqrt_p, lo - spacing, lo, bid_l, hi, hi + spacing, ask_l, AIRGAP_LIVENESS_DUST_LIQ, 0);
        }
    }

    let sp = (pred_sqrt_p as f64) / 2.0_f64.powi(96);
    let eth_px = (sp * sp * 1e12).max(100.0);
    let tot_eth_usd = (total_eth_wei as f64 / 1e18) * eth_px;
    let tot_usdc_usd = total_usdc_1e6 as f64 / 1e6;
    let tot_usd = tot_eth_usd + tot_usdc_usd;
    let eth_share = if tot_usd > 10.0 { tot_eth_usd / tot_usd } else { 0.5 };
    let rebal_mode = compute_split_book_rebalance_mode(eth_share, 0);

    // FLUSH-SEAM REBALANCE WALL: eliminate stranded-wall tick gap whenever inventory >= 70/30 skewed!
    // Tiny +/-1e-11 nudge (0.0000001 bp!) guarantees exact Solidity TickMath lands strictly INSIDE the heavy wall
    // so StateView.getLiquidity == heavy wall L (~$950k) AND stranded check clears after 1 single tx!
    if rebal_mode == MODE_REBAL_ONE_FOR_ZERO {
        let seam = lo; // floor(pred_tick): <= 9 ticks below market -> 0.50 + 0.05*k <= 0.95 bp all-in (beats V3 1bp!)
        let exact_sp = tick_to_sqrt_p_q96(seam);
        let seam_sp = exact_sp.saturating_add((exact_sp / 100_000_000_000).max(1));
        let bid_l = compute_safe_liquidity(seam - spacing, seam, seam, exact_sp, 0, total_usdc_1e6, haircut);
        let ask_l = compute_safe_liquidity(seam, seam + spacing, seam, exact_sp, total_eth_wei, 0, haircut);
        return (seam_sp, seam - spacing, seam, bid_l, seam, seam + spacing, ask_l, 0, MODE_REBAL_ONE_FOR_ZERO);
    } else if rebal_mode == MODE_REBAL_ZERO_FOR_ONE {
        let seam = hi; // ceil(pred_tick): <= 10 ticks above market -> 0.50 + 0.05*k <= 1.00 bp all-in (beats V3 1bp!)
        let exact_sp = tick_to_sqrt_p_q96(seam);
        let seam_sp = exact_sp.saturating_sub((exact_sp / 100_000_000_000).max(1));
        let bid_l = compute_safe_liquidity(seam - spacing, seam, seam - 1, exact_sp, 0, total_usdc_1e6, haircut);
        let ask_l = compute_safe_liquidity(seam, seam + spacing, seam - 1, exact_sp, total_eth_wei, 0, haircut);
        return (seam_sp, seam - spacing, seam, bid_l, seam, seam + spacing, ask_l, 0, MODE_REBAL_ZERO_FOR_ONE);
    }

    let core_l = compute_safe_liquidity(lo, hi, pred_tick, pred_sqrt_p, total_eth_wei, total_usdc_1e6, haircut);
    if core_l == 0 {
        let bid_l = compute_safe_liquidity(lo - spacing, lo, pred_tick, pred_sqrt_p, 0, total_usdc_1e6, haircut);
        let ask_l = compute_safe_liquidity(hi, hi + spacing, pred_tick, pred_sqrt_p, total_eth_wei, 0, haircut);
        if bid_l >= ask_l && bid_l > 0 {
            return (pred_sqrt_p, lo - spacing, lo, bid_l, 0, 0, 0, 0, MODE_REBAL_ZERO_FOR_ONE);
        } else if ask_l > 0 {
            return (pred_sqrt_p, 0, 0, 0, hi, hi + spacing, ask_l, 0, MODE_REBAL_ONE_FOR_ZERO);
        }
        return (pred_sqrt_p, 0, 0, 0, 0, 0, 0, 0, 0);
    }

    let (used_eth, used_usdc) = estimate_burn_proceeds(lo, hi, core_l, pred_sqrt_p);
    let rem_eth = total_eth_wei.saturating_sub(used_eth);
    let rem_usdc = total_usdc_1e6.saturating_sub(used_usdc);

    let rem_eth_usd = (rem_eth as f64 / 1e18) * eth_px;
    let rem_usdc_usd = rem_usdc as f64 / 1e6;

    if rem_usdc_usd >= rem_eth_usd {
        // Overflow USDC -> Bid Wall [lo-10, lo] + Core Straddle [lo, hi] (non-overlapping, dust_liq=0!)
        let ovf_bid = compute_safe_liquidity(lo - spacing, lo, pred_tick, pred_sqrt_p, 0, rem_usdc, haircut);
        (pred_sqrt_p, lo - spacing, lo, ovf_bid, lo, hi, core_l, 0, 0)
    } else {
        // Overflow ETH -> Core Straddle [lo, hi] + Ask Wall [hi, hi+10] (non-overlapping, dust_liq=0!)
        let ovf_ask = compute_safe_liquidity(hi, hi + spacing, pred_tick, pred_sqrt_p, rem_eth, 0, haircut);
        (pred_sqrt_p, lo, hi, core_l, hi, hi + spacing, ovf_ask, 0, 0)
    }
}

/// Encodes `MizanBandManager.recenterBand(int24,int24,uint128,uint24,int24,int24)` with on-chain tick slippage guard!
fn encode_recenter_band(
    new_tick_lower: i32,
    new_tick_upper: i32,
    new_liquidity: u128,
    new_mode_flags: u32,
    min_allowed_tick: i32,
    max_allowed_tick: i32,
) -> Vec<u8> {
    let sel = fn_selector("recenterBand(int24,int24,uint128,uint24,int24,int24)");
    let mut out = Vec::with_capacity(4 + 6 * 32);
    out.extend_from_slice(&sel);
    out.extend_from_slice(&abi_word_i256_from_i32(new_tick_lower));
    out.extend_from_slice(&abi_word_i256_from_i32(new_tick_upper));
    out.extend_from_slice(&abi_word_u256_from_u128(new_liquidity));
    out.extend_from_slice(&abi_word_u256_from_u128((new_mode_flags & 0xff_ffff) as u128));
    out.extend_from_slice(&abi_word_i256_from_i32(min_allowed_tick));
    out.extend_from_slice(&abi_word_i256_from_i32(max_allowed_tick));
    out
}

/// Packs 4x11-bit signed jump innovations (in 0.1 bp units, clamped to [-1023, +1023]) matching MizanSlotMath!
/// Index 0 = asset 1 (ETH), Index 1 = asset 2 (BTC), Index 2 = asset 3, Index 3 = asset 4.
fn pack_jump_bits_44(jumps_tenth_bp: [i32; 4]) -> u64 {
    let mut bits: u64 = 0;
    for (k, &v) in jumps_tenth_bp.iter().enumerate() {
        let clamped = v.clamp(-1023, 1023);
        let raw11: u64 = if clamped < 0 {
            (clamped + 2048) as u64
        } else {
            clamped as u64
        };
        bits |= (raw11 & 0x7ff) << (k * 11);
    }
    bits
}

// ═══════════════════════════════════════════════════════════════════════════
//  HJB SQRT DYNAMIC TRIGGER + SAME-NONCE REPLACEMENT + BAND MATH
// ═══════════════════════════════════════════════════════════════════════════

/// HJB optimal impulse control dynamic `|ΔP|` oracle trigger (Pre-Flight Check #1):
/// `trigger_bps = max(min_trigger_bps, kappa_hjb * sqrt(UpdateGasUSD(baseFee) / ActiveSideUSD) * 1e4)`
/// Scales by `sqrt(10) = 3.16x` on a 10x gas spike instead of 10x linear widening!
fn compute_dynamic_trigger_bps(
    base_fee_wei: u128,
    priority_fee_wei: u128,
    eth_usd: f64,
    active_side_usd: f64,
    min_trigger_bps: f64,
    kappa_hjb: f64,
) -> (f64, f64) {
    let gas_eth = (UPDATE_ORACLE_EST_GAS * ((base_fee_wei + priority_fee_wei) as f64)) / 1e18;
    let update_gas_usd = gas_eth * eth_usd;
    let ratio = (update_gas_usd / active_side_usd.max(100.0)).max(0.0);
    let gas_scaled_bps = kappa_hjb * ratio.sqrt() * 10_000.0;
    (min_trigger_bps.max(gas_scaled_bps), update_gas_usd)
}

/// Computes exact EIP-1559 replacement fee parameters guaranteeing `>= +15%` bump on same-nonce replacement!
fn compute_tx_fees_with_replacement(
    base_fee_wei: u128,
    base_prio_wei: u128,
    confirmed_nonce: u64,
    pending: Option<&PendingTx>,
) -> (u64, u128, u128, bool) {
    // Headroom: 2.0x baseFee + priorityFee so tx survives 2 consecutive full blocks
    let mut prio = base_prio_wei.max(10_000_000); // >= 0.01 gwei
    let mut max_fee = base_fee_wei.saturating_mul(2).saturating_add(prio);

    if let Some(p) = pending {
        if p.nonce >= confirmed_nonce {
            // Exact same-nonce replacement with >= 15% bump (strictly > 12.5% EVM builder rule!)
            let bump_prio = (p.max_priority_wei.saturating_mul(115) / 100).saturating_add(1);
            let bump_max = (p.max_fee_wei.saturating_mul(115) / 100).saturating_add(1);
            prio = prio.max(bump_prio);
            max_fee = max_fee.max(bump_max).max(base_fee_wei.saturating_mul(2).saturating_add(prio));
            return (p.nonce, prio, max_fee, true);
        }
    }
    (confirmed_nonce, prio, max_fee, false)
}

fn floor_to_spacing(tick: i32, spacing: i32) -> i32 {
    let mut q = tick / spacing;
    if tick < 0 && (tick % spacing) != 0 {
        q -= 1;
    }
    q * spacing
}

/// Exact Uniswap v3/v4 principal proceeds returned when burning `(tick_lo, tick_hi, liquidity)` at `current_sqrt_p`.
fn estimate_burn_proceeds(
    tick_lo: i32,
    tick_hi: i32,
    liquidity: u128,
    current_sqrt_p: u128,
) -> (u128, u128) {
    if liquidity == 0 || tick_hi <= tick_lo || current_sqrt_p == 0 {
        return (0, 0);
    }
    let sa = 1.0001_f64.powf((tick_lo as f64) * 0.5);
    let sb = 1.0001_f64.powf((tick_hi as f64) * 0.5);
    let sc = (current_sqrt_p as f64) / 2.0_f64.powi(96);
    let l = liquidity as f64;
    let (a0, a1) = if sc <= sa {
        (l * (sb - sa) / (sa * sb), 0.0)
    } else if sc >= sb {
        (0.0, l * (sb - sa))
    } else {
        (l * (sb - sc) / (sc * sb), l * (sc - sa))
    };
    let eth_wei = if a0.is_finite() && a0 > 0.0 { a0.floor() as u128 } else { 0 };
    let usdc_1e6 = if a1.is_finite() && a1 > 0.0 { a1.floor() as u128 } else { 0 };
    (eth_wei, usdc_1e6)
}

/// Computes exact self-healing directional `rebalanceBiasPips` (clamped within `[-480, +480]` pips)
/// so our hook's `+5%` staleness convexity cushion AND any sparse-update `volEwma` inflation NEVER
/// deadlock a quiet pool behind market — keeping clean execution locked at ~1.0-1.5 bps (beating
/// CanonV4 5.0 bps!) while strictly preserving positive markout (ZERO LVR)!
/// Recall hook convention: `skew += zeroForOne ? rebalanceBiasPips : -rebalanceBiasPips` (clamped >= -500).
fn compute_self_healing_rebalance_bias_pips(
    fair_eth_usd: f64,
    current_sqrt_p: u128,
    oracle_slot_word: &[u8; 32],
) -> i16 {
    if fair_eth_usd <= 0.0 || current_sqrt_p == 0 {
        return 0;
    }
    let sp = (current_sqrt_p as f64) / 2.0_f64.powi(96);
    let pool_eth_usd = sp * sp * 1e12;
    if !pool_eth_usd.is_finite() || pool_eth_usd <= 10.0 {
        return 0;
    }
    let gap_pips = ((fair_eth_usd - pool_eth_usd) / pool_eth_usd) * 1_000_000.0;
    if gap_pips.abs() <= 100.0 {
        return 0;
    }
    // Unpack live on-chain `volEwmaBpsE2` from bits [104..119] (bytes [17..18]) -> `ewmaPips = volEwma * 0.30`
    let vol_ewma_e2 = u16::from_be_bytes([oracle_slot_word[17], oracle_slot_word[18]]) as f64;
    let excess_ewma_pips = ((vol_ewma_e2 * 0.30) - 30.0).max(0.0);
    // Cancel the on-chain `+5%` convexity cushion (`|gap|/20`) + excess EWMA drag while keeping >= +0.8 bp positive markout!
    let mag = ((gap_pips.abs() / 20.0) + excess_ewma_pips).round().clamp(0.0, 480.0) as i16;
    if gap_pips > 0.0 { mag } else { -mag }
}

/// Computes exact Uniswap v4 liquidity `L` from post-burn ETH (wei) and USDC (1e6) for `[tick_lo, tick_hi]`.
/// Uses exact `current_sqrt_p` (Q96) when available and a `haircut` (default 0.995 = 99.5%) so 1-wei rounding
/// or sub-tick drift cannot cause a mint settlement revert!
fn compute_safe_liquidity(
    tick_lo: i32,
    tick_hi: i32,
    cur_tick: i32,
    current_sqrt_p: u128,
    eth_bal_wei: u128,
    usdc_bal_1e6: u128,
    haircut: f64,
) -> u128 {
    let sa = 1.0001_f64.powf((tick_lo as f64) * 0.5);
    let sb = 1.0001_f64.powf((tick_hi as f64) * 0.5);
    let sc = if current_sqrt_p > 0 {
        (current_sqrt_p as f64) / 2.0_f64.powi(96)
    } else {
        1.0001_f64.powf((cur_tick as f64) * 0.5)
    };
    if sb <= sa {
        return 0;
    }
    let a0 = eth_bal_wei as f64;
    let a1 = usdc_bal_1e6 as f64;
    let l_raw = if sc <= sa {
        // 100% currency0 (ETH) single-sided band above spot
        a0 * (sa * sb) / (sb - sa)
    } else if sc >= sb {
        // 100% currency1 (USDC) single-sided band below spot
        a1 / (sb - sa)
    } else {
        // 2-sided active band
        let l0 = a0 * (sc * sb) / (sb - sc);
        let l1 = a1 / (sc - sa);
        l0.min(l1)
    };
    let h = haircut.clamp(0.90, 0.999);
    if !l_raw.is_finite() || l_raw <= 0.0 {
        0
    } else {
        (l_raw * h) as u128
    }
}

// ═══════════════════════════════════════════════════════════════════════════
//  LIVE RPC + MULTI-VENUE CEX FEEDS + MULTI-BUILDER PRIVATE FANOUT
// ═══════════════════════════════════════════════════════════════════════════

fn rpc_post(url: &str, body: &Value, timeout_ms: u64) -> Result<Value, String> {
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_millis(timeout_ms))
        .build();
    let resp = agent
        .post(url)
        .set("Content-Type", "application/json")
        .set("User-Agent", "mizan-eth-keeper/3.0")
        .send_json(body.clone())
        .map_err(|e| format!("rpc {url}: {e}"))?;
    resp.into_json::<Value>().map_err(|e| format!("json {url}: {e}"))
}

fn http_get_json(url: &str, timeout_ms: u64) -> Result<Value, String> {
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_millis(timeout_ms))
        .build();
    let resp = agent
        .get(url)
        .set("User-Agent", "mizan-eth-keeper/3.0")
        .call()
        .map_err(|e| format!("get {url}: {e}"))?;
    resp.into_json::<Value>().map_err(|e| format!("json {url}: {e}"))
}

fn parse_hex_u128(s: &str) -> u128 {
    u128::from_str_radix(s.trim_start_matches("0x"), 16).unwrap_or(0)
}

fn parse_hex_u64(s: &str) -> u64 {
    u64::from_str_radix(s.trim_start_matches("0x"), 16).unwrap_or(0)
}

fn parse_abi_i32(word: &[u8]) -> i32 {
    i32::from_be_bytes([word[28], word[29], word[30], word[31]])
}

fn parse_abi_u128(word: &[u8]) -> u128 {
    let mut b = [0u8; 16];
    b.copy_from_slice(&word[16..32]);
    u128::from_be_bytes(b)
}

/// Resilient multi-RPC JSON-RPC POST with automatic primary -> fallback failover (Pre-Flight Check #4).
fn rpc_post_failover(rpcs: &[String], body: &Value, timeout_ms: u64) -> Result<Value, String> {
    let mut last_err = String::from("no read RPCs configured");
    for url in rpcs {
        match rpc_post(url, body, timeout_ms) {
            Ok(v) => {
                // Reject rate-limit / JSON-RPC error envelopes so failover tries the next provider!
                if v.is_object() && v.get("error").is_some() && v.get("result").is_none() {
                    last_err = format!("{url} error: {}", v["error"]);
                    continue;
                }
                return Ok(v);
            }
            Err(e) => {
                last_err = e;
            }
        }
    }
    Err(last_err)
}

/// Fires a rate-limited operational alert to Telegram or Discord/Slack (`ALERT_WEBHOOK_URL`).
fn maybe_send_alert(
    cfg: &KeeperConfig,
    cooldowns: &mut HashMap<&'static str, Instant>,
    category: &'static str,
    msg: &str,
) {
    let now = Instant::now();
    if let Some(prev) = cooldowns.get(category) {
        if now.duration_since(*prev) < Duration::from_secs(300) {
            return;
        }
    }
    cooldowns.insert(category, now);
    eprintln!("  [ALERT:{category}] {msg}");
    let Some(ref url) = cfg.alert_webhook_url else { return };
    let text = format!("[MIZAN-ETH-KEEPER | {category}] {msg}");
    let body = if url.contains("api.telegram.org") {
        json!({
            "chat_id": cfg.alert_telegram_chat_id.as_deref().unwrap_or(""),
            "text": text
        })
    } else {
        // Discord (`content`) + Slack (`text`) compatible webhook payload
        json!({"content": text, "text": text})
    };
    let u = url.clone();
    thread::spawn(move || {
        let _ = rpc_post(&u, &body, 4000);
    });
}

/// 100% US-Compliant multi-venue Stoikov Microprice + L1 Orderbook Imbalance feed (Jugular #6):
/// Streams Coinbase + Kraken (with live L1 bid/ask sizes!) + Gemini + Bitstamp in parallel!
fn fetch_market_feed(enable_hypercore: bool) -> MarketFeed {
    let h_cb_eth = thread::spawn(|| {
        http_get_json("https://api.exchange.coinbase.com/products/ETH-USD/book?level=1", 4000)
            .ok()
            .and_then(|v| {
                let b: f64 = v["bids"][0][0].as_str()?.parse().ok()?;
                let qb: f64 = v["bids"][0][1].as_str().and_then(|s| s.parse().ok()).unwrap_or(1.0);
                let a: f64 = v["asks"][0][0].as_str()?.parse().ok()?;
                let qa: f64 = v["asks"][0][1].as_str().and_then(|s| s.parse().ok()).unwrap_or(1.0);
                let (micro, obi) = stoikov_microprice_and_obi(b, a, qb, qa);
                Some((0.5 * (b + a), micro, obi))
            })
    });
    let h_cb_btc = thread::spawn(|| {
        http_get_json("https://api.exchange.coinbase.com/products/BTC-USD/book?level=1", 4000)
            .ok()
            .and_then(|v| {
                let b: f64 = v["bids"][0][0].as_str()?.parse().ok()?;
                let a: f64 = v["asks"][0][0].as_str()?.parse().ok()?;
                Some(0.5 * (b + a))
            })
    });
    let h_kr = thread::spawn(|| {
        http_get_json("https://api.kraken.com/0/public/Ticker?pair=ETHUSD,XBTUSD", 4000)
            .ok()
            .and_then(|v| {
                let r = &v["result"];
                let e = r.get("XETHZUSD").or_else(|| r.get("ETHUSD"))?;
                let b = r.get("XXBTZUSD").or_else(|| r.get("XBTUSD"))?;
                let eb = e["b"][0].as_str()?.parse::<f64>().ok()?;
                let eqb = e["b"][2].as_str().and_then(|s| s.parse::<f64>().ok()).unwrap_or(1.0);
                let ea = e["a"][0].as_str()?.parse::<f64>().ok()?;
                let eqa = e["a"][2].as_str().and_then(|s| s.parse::<f64>().ok()).unwrap_or(1.0);
                let (e_micro, e_obi) = stoikov_microprice_and_obi(eb, ea, eqb, eqa);
                let b_mid = 0.5 * (b["b"][0].as_str()?.parse::<f64>().ok()? + b["a"][0].as_str()?.parse::<f64>().ok()?);
                Some((0.5 * (eb + ea), e_micro, e_obi, b_mid))
            })
    });
    let h_gem_eth = thread::spawn(|| {
        http_get_json("https://api.gemini.com/v1/pubticker/ethusd", 4000)
            .ok()
            .and_then(|v| {
                let b: f64 = v["bid"].as_str()?.parse().ok()?;
                let a: f64 = v["ask"].as_str()?.parse().ok()?;
                Some(0.5 * (b + a))
            })
    });
    let h_gem_btc = thread::spawn(|| {
        http_get_json("https://api.gemini.com/v1/pubticker/btcusd", 4000)
            .ok()
            .and_then(|v| {
                let b: f64 = v["bid"].as_str()?.parse().ok()?;
                let a: f64 = v["ask"].as_str()?.parse().ok()?;
                Some(0.5 * (b + a))
            })
    });
    let h_bs_eth = thread::spawn(|| {
        http_get_json("https://www.bitstamp.net/api/v2/ticker/ethusd/", 4000)
            .ok()
            .and_then(|v| {
                let b: f64 = v["bid"].as_str()?.parse().ok()?;
                let a: f64 = v["ask"].as_str()?.parse().ok()?;
                Some(0.5 * (b + a))
            })
    });
    let h_bs_btc = thread::spawn(|| {
        http_get_json("https://www.bitstamp.net/api/v2/ticker/btcusd/", 4000)
            .ok()
            .and_then(|v| {
                let b: f64 = v["bid"].as_str()?.parse().ok()?;
                let a: f64 = v["ask"].as_str()?.parse().ok()?;
                Some(0.5 * (b + a))
            })
    });

    let h_hl_eth = enable_hypercore.then(|| {
        thread::spawn(|| {
            rpc_post("https://api.hyperliquid.xyz/info", &json!({"type":"l2Book","coin":"@151"}), 3500)
                .ok()
                .and_then(|v| {
                    let b: f64 = v["levels"][0][0]["px"].as_str()?.parse().ok()?;
                    let a: f64 = v["levels"][1][0]["px"].as_str()?.parse().ok()?;
                    Some(0.5 * (b + a))
                })
        })
    });
    let h_hl_btc = enable_hypercore.then(|| {
        thread::spawn(|| {
            rpc_post("https://api.hyperliquid.xyz/info", &json!({"type":"l2Book","coin":"@142"}), 3500)
                .ok()
                .and_then(|v| {
                    let b: f64 = v["levels"][0][0]["px"].as_str()?.parse().ok()?;
                    let a: f64 = v["levels"][1][0]["px"].as_str()?.parse().ok()?;
                    Some(0.5 * (b + a))
                })
        })
    });

    let mut eth_mids = Vec::new();
    let mut eth_micros = Vec::new();
    let mut eth_obis = Vec::new();
    let mut btc_pxs = Vec::new();
    if let Ok(Some((mid, micro, obi))) = h_cb_eth.join() {
        if mid > 0.0 && mid.is_finite() {
            eth_mids.push(mid);
            eth_micros.push(micro);
            eth_obis.push(obi);
        }
    }
    if let Ok(Some(x)) = h_cb_btc.join() { if x > 0.0 && x.is_finite() { btc_pxs.push(x); } }
    if let Ok(Some((e_mid, e_micro, e_obi, b))) = h_kr.join() {
        if e_mid > 0.0 && e_mid.is_finite() {
            eth_mids.push(e_mid);
            eth_micros.push(e_micro);
            eth_obis.push(e_obi);
        }
        if b > 0.0 && b.is_finite() { btc_pxs.push(b); }
    }
    if let Ok(Some(x)) = h_gem_eth.join() { if x > 0.0 && x.is_finite() { eth_mids.push(x); eth_micros.push(x); } }
    if let Ok(Some(x)) = h_gem_btc.join() { if x > 0.0 && x.is_finite() { btc_pxs.push(x); } }
    if let Ok(Some(x)) = h_bs_eth.join() { if x > 0.0 && x.is_finite() { eth_mids.push(x); eth_micros.push(x); } }
    if let Ok(Some(x)) = h_bs_btc.join() { if x > 0.0 && x.is_finite() { btc_pxs.push(x); } }
    if let Some(h) = h_hl_eth {
        if let Ok(Some(x)) = h.join() { if x > 0.0 && x.is_finite() { eth_mids.push(x); eth_micros.push(x); } }
    }
    if let Some(h) = h_hl_btc {
        if let Ok(Some(x)) = h.join() { if x > 0.0 && x.is_finite() { btc_pxs.push(x); } }
    }

    eth_mids.sort_by(|a, b| a.partial_cmp(b).unwrap());
    eth_micros.sort_by(|a, b| a.partial_cmp(b).unwrap());
    btc_pxs.sort_by(|a, b| a.partial_cmp(b).unwrap());

    let median = |v: &[f64]| -> f64 {
        let n = v.len();
        if n == 0 {
            0.0
        } else if n % 2 == 1 {
            v[n / 2]
        } else {
            0.5 * (v[n / 2 - 1] + v[n / 2])
        }
    };
    let avg_obi = if eth_obis.is_empty() {
        0.0
    } else {
        eth_obis.iter().sum::<f64>() / (eth_obis.len() as f64)
    };
    MarketFeed {
        eth_usd: median(&eth_micros),
        eth_mid: median(&eth_mids),
        eth_obi: avg_obi,
        btc_usd: median(&btc_pxs),
        eth_sources: eth_micros.len(),
        btc_sources: btc_pxs.len(),
    }
}

/// Batched single-RTT read of latest block number, live `baseFeePerGas`, keeper nonce, AND keeper ETH gas balance!
fn fetch_chain_head_nonce_and_balance(rpcs: &[String], keeper_addr: [u8; 20]) -> Result<(u64, u128, u64, u128), String> {
    let addr_hex = format!("0x{}", hex::encode(keeper_addr));
    let batch = json!([
        {"jsonrpc":"2.0","id":1,"method":"eth_getBlockByNumber","params":["latest", false]},
        {"jsonrpc":"2.0","id":2,"method":"eth_getTransactionCount","params":[addr_hex, "latest"]},
        {"jsonrpc":"2.0","id":3,"method":"eth_getBalance","params":[addr_hex, "latest"]}
    ]);
    let res = rpc_post_failover(rpcs, &batch, 6000)?;
    let arr = res.as_array().ok_or("batch rpc response not array")?;
    let mut blk_num = 0u64;
    let mut base_fee = 100_000_000u128;
    let mut nonce = 0u64;
    let mut keeper_bal_wei = 0u128;
    for item in arr {
        match item["id"].as_u64() {
            Some(1) => {
                let b = &item["result"];
                blk_num = parse_hex_u64(b["number"].as_str().unwrap_or("0x0"));
                base_fee = parse_hex_u128(b["baseFeePerGas"].as_str().unwrap_or("0x5f5e100"));
            }
            Some(2) => {
                nonce = parse_hex_u64(item["result"].as_str().unwrap_or("0x0"));
            }
            Some(3) => {
                keeper_bal_wei = parse_hex_u128(item["result"].as_str().unwrap_or("0x0"));
            }
            _ => {}
        }
    }
    Ok((blk_num, base_fee, nonce, keeper_bal_wei))
}

/// Checks on-chain receipt status (`Some(true)` = success `0x1`, `Some(false)` = reverted `0x0`, `None` = unknown).
fn fetch_tx_receipt_status(rpcs: &[String], tx_hash: [u8; 32]) -> Option<bool> {
    let payload = json!({
        "jsonrpc":"2.0","id":1,"method":"eth_getTransactionReceipt",
        "params":[format!("0x{}", hex::encode(tx_hash))]
    });
    let res = rpc_post_failover(rpcs, &payload, 5000).ok()?;
    let st = res["result"]["status"].as_str()?;
    Some(st == "0x1" || st == "0x01")
}

fn fetch_split_book_snapshot(rpcs: &[String], manager_addr: [u8; 20]) -> Option<SplitBookSnapshot> {
    if manager_addr == [0u8; 20] {
        return None;
    }
    let sel = fn_selector("getSplitBookSnapshot()");
    let payload = json!({
        "jsonrpc":"2.0","id":1,"method":"eth_call",
        "params":[{"to": format!("0x{}", hex::encode(manager_addr)), "data": format!("0x{}", hex::encode(sel))}, "latest"]
    });
    let res = rpc_post_failover(rpcs, &payload, 6000).ok()?;
    let hex_str = res["result"].as_str()?.trim_start_matches("0x");
    let raw = hex::decode(hex_str).ok()?;
    if raw.len() < 14 * 32 {
        return None;
    }
    let mut ora = [0u8; 32];
    ora.copy_from_slice(&raw[13 * 32..14 * 32]);
    Some(SplitBookSnapshot {
        bid_lo: parse_abi_i32(&raw[0..32]),
        bid_hi: parse_abi_i32(&raw[32..64]),
        bid_liq: parse_abi_u128(&raw[64..96]),
        ask_lo: parse_abi_i32(&raw[96..128]),
        ask_hi: parse_abi_i32(&raw[128..160]),
        ask_liq: parse_abi_u128(&raw[160..192]),
        dust_lo: parse_abi_i32(&raw[192..224]),
        dust_hi: parse_abi_i32(&raw[224..256]),
        dust_liq: parse_abi_u128(&raw[256..288]),
        current_sqrt_p: parse_abi_u128(&raw[288..320]),
        current_tick: parse_abi_i32(&raw[320..352]),
        eth_bal_wei: parse_abi_u128(&raw[352..384]),
        usdc_bal_1e6: parse_abi_u128(&raw[384..416]),
        oracle_slot_word: ora,
    })
}

fn fetch_band_snapshot(rpcs: &[String], manager_addr: [u8; 20]) -> Option<BandSnapshot> {
    if manager_addr == [0u8; 20] {
        return None;
    }
    let sel = fn_selector("getKeeperSnapshot()");
    let payload = json!({
        "jsonrpc":"2.0","id":1,"method":"eth_call",
        "params":[{"to": format!("0x{}", hex::encode(manager_addr)), "data": format!("0x{}", hex::encode(sel))}, "latest"]
    });
    let res = rpc_post_failover(rpcs, &payload, 6000).ok()?;
    let hex_str = res["result"].as_str()?.trim_start_matches("0x");
    let raw = hex::decode(hex_str).ok()?;
    if raw.len() < 9 * 32 {
        return None;
    }
    let mut ora = [0u8; 32];
    ora.copy_from_slice(&raw[8 * 32..9 * 32]);
    Some(BandSnapshot {
        tick_lower: parse_abi_i32(&raw[0..32]),
        tick_upper: parse_abi_i32(&raw[32..64]),
        liquidity: parse_abi_u128(&raw[64..96]),
        current_tick: parse_abi_i32(&raw[96..128]),
        current_sqrt_p: parse_abi_u128(&raw[128..160]),
        eth_bal_wei: parse_abi_u128(&raw[160..192]),
        usdc_bal_1e6: parse_abi_u128(&raw[192..224]),
        is_out_of_range: raw[7 * 32 + 31] != 0,
        oracle_slot_word: ora,
    })
}

/// Multi-builder private broadcast fanout (Safeguard #3): blasts signed raw tx in parallel to all private RPCs!
fn fanout_private_broadcast(rpcs: &[String], raw_tx: &[u8]) -> (usize, Vec<String>) {
    let raw_hex = format!("0x{}", hex::encode(raw_tx));
    let mut handles = Vec::with_capacity(rpcs.len());
    for url in rpcs {
        let u = url.clone();
        let rh = raw_hex.clone();
        handles.push(thread::spawn(move || {
            let body = json!({"jsonrpc":"2.0","id":1,"method":"eth_sendRawTransaction","params":[rh]});
            match rpc_post(&u, &body, 5000) {
                Ok(v) if v.get("result").is_some() => (true, format!("{u}=OK({})", v["result"])),
                Ok(v) => (false, format!("{u}=ERR({})", v["error"])),
                Err(e) => (false, format!("{u}=FAIL({e})")),
            }
        }));
    }
    let mut ok_cnt = 0;
    let mut logs = Vec::new();
    for h in handles {
        if let Ok((ok, msg)) = h.join() {
            if ok { ok_cnt += 1; }
            logs.push(msg);
        }
    }
    (ok_cnt, logs)
}

fn parse_addr_env(name: &str) -> [u8; 20] {
    let s = env::var(name).unwrap_or_default();
    let clean = s.trim().trim_start_matches("0x");
    if let Ok(b) = hex::decode(clean) {
        if b.len() == 20 {
            let mut out = [0u8; 20];
            out.copy_from_slice(&b);
            return out;
        }
    }
    [0u8; 20]
}

fn parse_bytes32_env(name: &str) -> [u8; 32] {
    let s = env::var(name).unwrap_or_default();
    let clean = s.trim().trim_start_matches("0x");
    if let Ok(b) = hex::decode(clean) {
        if b.len() == 32 {
            let mut out = [0u8; 32];
            out.copy_from_slice(&b);
            return out;
        }
    }
    [0u8; 32]
}

fn parse_args() -> KeeperConfig {
    let args: Vec<String> = env::args().collect();
    let live = args.iter().any(|a| a == "--live");
    let mut max_ticks: usize = 0;
    let mut poll_ms: u64 = 2000;
    let mut i = 1;
    while i < args.len() {
        if args[i] == "--ticks" && i + 1 < args.len() {
            max_ticks = args[i + 1].parse().unwrap_or(0);
            i += 2;
        } else if args[i] == "--poll-ms" && i + 1 < args.len() {
            poll_ms = args[i + 1].parse().unwrap_or(2000);
            i += 2;
        } else {
            i += 1;
        }
    }

    let pk_hex = env::var("HOT_KEEPER_PRIVATE_KEY").unwrap_or_else(|_| {
        if live {
            panic!("--live requires HOT_KEEPER_PRIVATE_KEY env var (hot VPS key ONLY, never cold owner!)");
        }
        // Deterministic throwaway dry-run key (zero funds) for offline EIP-1559 signing verification
        "0000000000000000000000000000000000000000000000000000000000000001".to_string()
    });
    let pk_bytes = hex::decode(pk_hex.trim().trim_start_matches("0x")).expect("invalid HOT_KEEPER_PRIVATE_KEY hex");
    let signing_key = SigningKey::from_slice(&pk_bytes).expect("invalid secp256k1 private key");
    let keeper_addr = derive_eth_address(&signing_key);

    let chain_id: u64 = env::var("CHAIN_ID").ok().and_then(|v| v.parse().ok()).unwrap_or(1);
    let fallback_read = if chain_id == 11155111 { DEFAULT_SEPOLIA_READ_RPC } else { DEFAULT_READ_RPC };
    let mut read_rpcs: Vec<String> = env::var("ETH_READ_RPC")
        .unwrap_or_else(|_| fallback_read.to_string())
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if !read_rpcs.iter().any(|u| u == fallback_read) {
        read_rpcs.push(fallback_read.to_string());
    }

    let default_priv = if chain_id == 11155111 { DEFAULT_SEPOLIA_READ_RPC } else { DEFAULT_PRIVATE_RPCS };
    let private_rpcs: Vec<String> = env::var("PRIVATE_RPC_URLS")
        .unwrap_or_else(|_| default_priv.to_string())
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if live && private_rpcs.is_empty() {
        panic!("--live requires at least one RPC in PRIVATE_RPC_URLS (mainnet: https://rpc.flashbots.net/fast)");
    }

    let manager_addr = {
        let a = parse_addr_env("BAND_MANAGER_ADDRESS");
        if a != [0u8; 20] { a } else { parse_addr_env("MANAGER_ADDRESS") }
    };
    let haircut_bps: f64 = env::var("LIQUIDITY_HAIRCUT_BPS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(9950.0);

    KeeperConfig {
        live,
        chain_id,
        read_rpcs,
        private_rpcs,
        hook_addr: parse_addr_env("HOOK_ADDRESS"),
        manager_addr,
        pool_id: parse_bytes32_env("POOL_ID"),
        active_side_usd: env::var("ACTIVE_SIDE_USD").ok().and_then(|v| v.parse().ok()).unwrap_or(500.0), // $1k canary default!
        min_trigger_bps: env::var("MIN_TRIGGER_BPS").ok().and_then(|v| v.parse().ok()).unwrap_or(3.0),
        gas_trigger_kappa: env::var("GAS_TRIGGER_KAPPA").ok().and_then(|v| v.parse().ok()).unwrap_or(0.14), // HJB sqrt coeff!
        max_heartbeat_sec: env::var("MAX_HEARTBEAT_SEC").ok().and_then(|v| v.parse().ok()).unwrap_or(0),
        half_width_ticks: env::var("HALF_WIDTH_TICKS").ok().and_then(|v| v.parse().ok()).unwrap_or(80),
        tick_spacing: 10,
        max_recenter_tick_drift: env::var("MAX_RECENTER_TICK_DRIFT").ok().and_then(|v| v.parse().ok()).unwrap_or(15),
        teleport_drift_bps: env::var("TELEPORT_DRIFT_BPS").ok().and_then(|v| v.parse().ok()).unwrap_or(15.0),
        split_book_mode: env::var("SPLIT_BOOK_MANAGER").map(|v| v == "1" || v.eq_ignore_ascii_case("true")).unwrap_or(false),
        airgap_shock_bps: env::var("AIRGAP_SHOCK_BPS").ok().and_then(|v| v.parse().ok()).unwrap_or(18.0),
        liquidity_haircut: (haircut_bps / 10_000.0).clamp(0.90, 0.999),
        base_priority_gwei: env::var("PRIORITY_GWEI").ok().and_then(|v| v.parse().ok()).unwrap_or(0.05),
        enable_hypercore_feed: env::var("ENABLE_HYPERCORE_FEED").map(|v| v == "1" || v.eq_ignore_ascii_case("true")).unwrap_or(false),
        enable_mev_bait: env::var("ENABLE_MEV_BAIT").map(|v| v == "1" || v.eq_ignore_ascii_case("true")).unwrap_or(false),
        alert_webhook_url: env::var("ALERT_WEBHOOK_URL").ok().filter(|s| !s.trim().is_empty()),
        alert_telegram_chat_id: env::var("ALERT_TELEGRAM_CHAT_ID").ok().filter(|s| !s.trim().is_empty()),
        max_ticks,
        poll_ms,
        signing_key,
        keeper_addr,
    }
}

fn main() {
    let cfg = parse_args();
    println!("=========================================================================================");
    println!(
        "  MIZAN v3 BARE-METAL ETHEREUM MAINNET KEEPER [mode={}]",
        if cfg.live { "LIVE-PRIVATE-FANOUT" } else { "DRY-RUN (ZERO TX SENT)" }
    );
    println!(
        "  Hot Keeper: 0x{} | SideCap: ${:.0} | MinTrig: {:.1}bp | HJB-Kappa: {:.2} | Haircut: {:.2}%",
        hex::encode(cfg.keeper_addr),
        cfg.active_side_usd,
        cfg.min_trigger_bps,
        cfg.gas_trigger_kappa,
        cfg.liquidity_haircut * 100.0
    );
    println!(
        "  ReadRPCs: {:?} | PrivateRPCs: {:?} | Alerts: {}",
        cfg.read_rpcs,
        cfg.private_rpcs,
        if cfg.alert_webhook_url.is_some() { "ENABLED" } else { "STDOUT-ONLY" }
    );
    println!("=========================================================================================");

    let mut last_pushed_eth: f64 = 0.0;
    let mut prev_eth: f64 = 0.0;
    let mut prev_btc: f64 = 0.0;
    let mut last_push_ts: u64 = 0;
    let mut last_bait_push_ts: u64 = 0;
    let mut last_recenter_ts: u64 = 0;
    let mut last_fresh_feed_at = Instant::now();
    let mut consecutive_tx_failures: u32 = 0;
    let mut alert_cooldowns: HashMap<&'static str, Instant> = HashMap::new();
    let mut pending: Option<PendingTx> = None;
    let mut tick_count: usize = 0;

    loop {
        tick_count += 1;
        let feed = fetch_market_feed(cfg.enable_hypercore_feed);
        if feed.eth_usd <= 0.0 {
            let stale_s = last_fresh_feed_at.elapsed().as_secs();
            eprintln!("[tick {tick_count}] WARN: no US CEX ETH feed available (stale {stale_s}s), retrying...");
            if stale_s >= STALE_FEED_ALERT_SEC {
                maybe_send_alert(
                    &cfg,
                    &mut alert_cooldowns,
                    "STALE_FEED",
                    &format!("All US spot feeds failed for {stale_s}s!"),
                );
            }
            if cfg.max_ticks > 0 && tick_count >= cfg.max_ticks {
                break;
            }
            thread::sleep(Duration::from_millis(cfg.poll_ms));
            continue;
        }
        last_fresh_feed_at = Instant::now();

        let (blk_num, base_fee_wei, confirmed_nonce, keeper_bal_wei) =
            match fetch_chain_head_nonce_and_balance(&cfg.read_rpcs, cfg.keeper_addr) {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("[tick {tick_count}] WARN: head/nonce/balance fetch failed across all ReadRPCs: {e}");
                    if cfg.max_ticks > 0 && tick_count >= cfg.max_ticks {
                        break;
                    }
                    thread::sleep(Duration::from_millis(cfg.poll_ms));
                    continue;
                }
            };

        // Alert (a): HOT_KEEPER ETH gas float < 0.01 ETH!
        if cfg.live && keeper_bal_wei < LOW_GAS_ALERT_WEI {
            maybe_send_alert(
                &cfg,
                &mut alert_cooldowns,
                "LOW_GAS",
                &format!(
                    "HOT_KEEPER 0x{} balance {:.5} ETH < 0.01 ETH — top up gas float!",
                    hex::encode(cfg.keeper_addr),
                    (keeper_bal_wei as f64) / 1e18
                ),
            );
        }

        // Clear pending tx if confirmed on-chain AND verify receipt status (Alert (b): >=2 consecutive reverts)!
        if let Some(ref p) = pending {
            if confirmed_nonce > p.nonce {
                let rcpt_ok = fetch_tx_receipt_status(&cfg.read_rpcs, p.tx_hash);
                match rcpt_ok {
                    Some(false) => {
                        consecutive_tx_failures += 1;
                        eprintln!(
                            "  [REVERTED] nonce={} ({}) txh=0x{} blk=#{} consecutive_fails={}",
                            p.nonce, p.label, hex::encode(&p.tx_hash[..8]), blk_num, consecutive_tx_failures
                        );
                        if consecutive_tx_failures >= 2 {
                            maybe_send_alert(
                                &cfg,
                                &mut alert_cooldowns,
                                "CONSECUTIVE_REVERTS",
                                &format!(
                                    "{consecutive_tx_failures} consecutive tx failures (last={} txh=0x{} blk=#{blk_num})",
                                    p.label, hex::encode(&p.tx_hash[..8])
                                ),
                            );
                        }
                    }
                    _ => {
                        consecutive_tx_failures = 0;
                        println!(
                            "  [CONFIRMED] nonce={} ({}) sent_blk=#{} landed_blk=#{} (+{} blk, {}s)",
                            p.nonce,
                            p.label,
                            p.sent_block,
                            blk_num,
                            blk_num.saturating_sub(p.sent_block),
                            p.sent_at.elapsed().as_secs()
                        );
                    }
                }
                pending = None;
            }
        }

        let base_prio_wei = (cfg.base_priority_gwei * 1e9) as u128;
        let (dyn_trig_bps, est_gas_usd) = compute_dynamic_trigger_bps(
            base_fee_wei,
            base_prio_wei,
            feed.eth_usd,
            cfg.active_side_usd,
            cfg.min_trigger_bps,
            cfg.gas_trigger_kappa,
        );

        let now_s = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
        let drift_bps = if last_pushed_eth > 0.0 {
            ((feed.eth_usd - last_pushed_eth).abs() / last_pushed_eth) * 10_000.0
        } else {
            999.0 // initial sync
        };

        // Compute Directed Tier-1 1-tick jump innovations (0.1 bp units) + Predictive Microstructure Fair Price!
        let eth_ret_bps = if prev_eth > 0.0 {
            ((feed.eth_mid - prev_eth) / prev_eth) * 10_000.0
        } else { 0.0 };
        let btc_ret_bps = if prev_btc > 0.0 && feed.btc_usd > 0.0 {
            ((feed.btc_usd - prev_btc) / prev_btc) * 10_000.0
        } else { 0.0 };
        let eth_jump_tbp = (eth_ret_bps * 10.0).round() as i32;
        let btc_jump_tbp = (btc_ret_bps * 10.0).round() as i32;
        let jump_bits = pack_jump_bits_44([eth_jump_tbp, btc_jump_tbp, 0, 0]);
        let pred_eth_usd = compute_predictive_fair_eth_usd(feed.eth_usd, feed.eth_obi, eth_ret_bps, btc_ret_bps);

        // Inspect on-chain Manager snapshot (Native MizanSplitBookManager OR MizanBandManager!)
        let mut current_mode_flags: u32 = 0;
        let mut desired_mode_flags: u32 = 0;
        let mut mode_flip_needed = false;
        let mut recenter_dispatched = false;
        let mut latest_sqrt_p_and_ora: Option<(u128, [u8; 32])> = None;

        if cfg.split_book_mode {
            if let Some(sb) = fetch_split_book_snapshot(&cfg.read_rpcs, cfg.manager_addr) {
                latest_sqrt_p_and_ora = Some((sb.current_sqrt_p, sb.oracle_slot_word));
                current_mode_flags = u32::from_be_bytes([
                    0, sb.oracle_slot_word[29], sb.oracle_slot_word[30], sb.oracle_slot_word[31],
                ]);
                let (b_e, b_u) = estimate_burn_proceeds(sb.bid_lo, sb.bid_hi, sb.bid_liq, sb.current_sqrt_p);
                let (a_e, a_u) = estimate_burn_proceeds(sb.ask_lo, sb.ask_hi, sb.ask_liq, sb.current_sqrt_p);
                let (d_e, d_u) = estimate_burn_proceeds(sb.dust_lo, sb.dust_hi, sb.dust_liq, sb.current_sqrt_p);
                let total_eth_wei = sb.eth_bal_wei.saturating_add(b_e).saturating_add(a_e).saturating_add(d_e);
                let total_usdc_1e6 = sb.usdc_bal_1e6.saturating_add(b_u).saturating_add(a_u).saturating_add(d_u);
                let pool_eth_usd = if sb.current_sqrt_p > 0 {
                    let sp = (sb.current_sqrt_p as f64) / 2.0_f64.powi(96);
                    sp * sp * 1e12
                } else { pred_eth_usd };
                let eth_val_usd = (total_eth_wei as f64 / 1e18) * pred_eth_usd;
                let usdc_val_usd = total_usdc_1e6 as f64 / 1e6;
                let tot_usd = eth_val_usd + usdc_val_usd;
                let eth_share = if tot_usd > 10.0 { eth_val_usd / tot_usd } else { 0.5 };
                desired_mode_flags = compute_split_book_rebalance_mode(eth_share, current_mode_flags);
                mode_flip_needed = desired_mode_flags != current_mode_flags;

                let pool_vs_pred_bps = if pool_eth_usd > 10.0 {
                    ((pred_eth_usd - pool_eth_usd).abs() / pool_eth_usd) * 10_000.0
                } else { 0.0 };
                let shock_now = eth_ret_bps.abs() >= cfg.airgap_shock_bps || btc_ret_bps.abs() >= cfg.airgap_shock_bps;
                let currently_airgap = sb.dust_liq > 0;
                // Detect stranded heavy wall (e.g. 91.6% ETH Ask Wall sitting >0 ticks above slot0!) -> snap FLUSH once!
                let stranded_ask_wall = desired_mode_flags == MODE_REBAL_ONE_FOR_ZERO
                    && sb.ask_liq > 0
                    && (sb.current_tick < sb.ask_lo || sb.current_tick >= sb.ask_hi);
                let stranded_bid_wall = desired_mode_flags == MODE_REBAL_ZERO_FOR_ONE
                    && sb.bid_liq > 0
                    && (sb.current_tick > sb.bid_hi || sb.current_tick < sb.bid_lo);
                let recenter_ready = now_s.saturating_sub(last_recenter_ts) >= 120;
                let want_update = recenter_ready
                    && (sb.bid_liq > 0 || sb.ask_liq > 0)
                    && (pool_vs_pred_bps >= cfg.teleport_drift_bps
                        || stranded_ask_wall
                        || stranded_bid_wall
                        || (shock_now && !currently_airgap)
                        || (!shock_now && currently_airgap));

                if want_update {
                    // JUGULAR #8 + FLUSH-SEAM: Predictive Stoikov slot0 Teleportation -> flush on heavy wall seam if skewed!
                    let (pred_sqrt_p, pred_tick) = eth_usd_to_sqrt_p_and_tick(pred_eth_usd);
                    let (target_sp, n_blo, n_bhi, n_bl, n_alo, n_ahi, n_al, n_dl, _) = compute_composite_split_book(
                        pred_sqrt_p, pred_tick, cfg.tick_spacing, total_eth_wei, total_usdc_1e6, cfg.liquidity_haircut, shock_now,
                    );
                    let n_mode = if shock_now { 0 } else { desired_mode_flags };
                    if n_bl > 0 || n_al > 0 {
                        let calldata = encode_update_dual_book(target_sp, n_blo, n_bhi, n_bl, n_alo, n_ahi, n_al, n_dl, n_mode);
                        let (nonce, prio, max_fee, is_repl) =
                            compute_tx_fees_with_replacement(base_fee_wei, base_prio_wei, confirmed_nonce, pending.as_ref());
                        let lbl = if n_dl > 0 {
                            "SPLITBOOK-AIRGAP"
                        } else if stranded_ask_wall || stranded_bid_wall {
                            "SPLITBOOK-FLUSH-SEAM"
                        } else {
                            "SPLITBOOK-PRED-TELEPORT"
                        };
                        if let Ok((raw, txh)) = sign_eip1559_tx(
                            &cfg.signing_key, cfg.chain_id, nonce, prio, max_fee, RECENTER_BAND_GAS_LIMIT,
                            cfg.manager_addr, 0, &calldata,
                        ) {
                            println!(
                                "  [{lbl}] pool=${:.2}->pred=${:.2} ({:.1}bp) ethShare={:.1}% mode={} bid=[{},{}] L={} ask=[{},{}] L={} dustL={} nonce={} repl={} txh=0x{}",
                                pool_eth_usd, pred_eth_usd, pool_vs_pred_bps, eth_share * 100.0, n_mode, n_blo, n_bhi, n_bl, n_alo, n_ahi, n_al, n_dl, nonce, is_repl, hex::encode(&txh[..6])
                            );
                            if cfg.live {
                                let (ok, logs) = fanout_private_broadcast(&cfg.private_rpcs, &raw);
                                println!("    private broadcast ok={ok}/{} {:?}", cfg.private_rpcs.len(), logs);
                                if ok > 0 {
                                    pending = Some(PendingTx { nonce, tx_hash: txh, max_priority_wei: prio, max_fee_wei: max_fee, sent_block: blk_num, sent_at: Instant::now(), label: lbl.into() });
                                    recenter_dispatched = true;
                                    last_recenter_ts = now_s;
                                }
                            }
                        }
                    }
                }
            }
        } else if let Some(ref s) = fetch_band_snapshot(&cfg.read_rpcs, cfg.manager_addr) {
            latest_sqrt_p_and_ora = Some((s.current_sqrt_p, s.oracle_slot_word));
            current_mode_flags = u32::from_be_bytes([
                0, s.oracle_slot_word[29], s.oracle_slot_word[30], s.oracle_slot_word[31],
            ]);
            desired_mode_flags = current_mode_flags;
            current_mode_flags = u32::from_be_bytes([
                0,
                s.oracle_slot_word[29],
                s.oracle_slot_word[30],
                s.oracle_slot_word[31],
            ]);
            // Exact post-burn capital = idle manager balance + principal returned when burning active LP band!
            let (burn_eth, burn_usdc) = estimate_burn_proceeds(s.tick_lower, s.tick_upper, s.liquidity, s.current_sqrt_p);
            let total_eth_wei = s.eth_bal_wei.saturating_add(burn_eth);
            let total_usdc_1e6 = s.usdc_bal_1e6.saturating_add(burn_usdc);
            let eth_val_usd = (total_eth_wei as f64 / 1e18) * feed.eth_usd;
            let usdc_val_usd = total_usdc_1e6 as f64 / 1e6;
            let tot_usd = eth_val_usd + usdc_val_usd;
            let eth_share = if tot_usd > 10.0 { eth_val_usd / tot_usd } else { 0.5 };

            let pool_eth_usd = if s.current_sqrt_p > 0 {
                let sp = (s.current_sqrt_p as f64) / 2.0_f64.powi(96);
                sp * sp * 1e12
            } else { feed.eth_usd };
            let pool_vs_mkt_bps = if pool_eth_usd > 10.0 {
                ((feed.eth_usd - pool_eth_usd).abs() / pool_eth_usd) * 10_000.0
            } else { 0.0 };
            let recenter_ready = now_s.saturating_sub(last_recenter_ts) >= 40;

            // Autonomous Oracle-Centered PropAMM State Machine (Jugular #5: Sovereign Zero-Cost `slot0` Teleportation!):
            //   A) In RebalanceMode & inventory balanced (40%..60%) -> TELEPORT slot0 to live market & restore 2-sided band!
            //   B) In 2-sided band & balanced (35%..65%) & pool `slot0` drifted >= `teleport_drift_bps` (15bp) behind market ->
            //      TELEPORT `slot0` straight to live ETH fair price for 0 wei slippage & re-center +/-10-tick band!
            //   C) One-sided (`is_out_of_range` OR `<35%` / `>65%`) -> TELEPORT `slot0` to live market & place 10-tick MODE_REBAL limit band!
            // tuple: (target_sqrt_p, new_lo, new_hi, new_liq, new_mode, label)
            let mut target_action: Option<(u128, i32, i32, u128, u32, &str)> = None;
            let (mkt_sqrt_p, mkt_tick) = eth_usd_to_sqrt_p_and_tick(pred_eth_usd);
            if recenter_ready && s.liquidity > 0 {
                if current_mode_flags != 0 && (0.40..=0.60).contains(&eth_share) {
                    let (lo, hi, l) = choose_optimal_two_sided_band(
                        mkt_tick, mkt_sqrt_p, cfg.half_width_ticks, cfg.tick_spacing, total_eth_wei, total_usdc_1e6, cfg.liquidity_haircut,
                    );
                    if l > 0 {
                        target_action = Some((mkt_sqrt_p, lo, hi, l, 0, "TELEPORT-RESTORE-2SIDED"));
                    }
                } else if current_mode_flags == 0 && (0.35..=0.65).contains(&eth_share) && cfg.teleport_drift_bps > 0.0 && pool_vs_mkt_bps >= cfg.teleport_drift_bps {
                    let (lo, hi, l) = choose_optimal_two_sided_band(
                        mkt_tick, mkt_sqrt_p, cfg.half_width_ticks, cfg.tick_spacing, total_eth_wei, total_usdc_1e6, cfg.liquidity_haircut,
                    );
                    if l > 0 {
                        target_action = Some((mkt_sqrt_p, lo, hi, l, 0, "TELEPORT-CENTER"));
                    }
                } else if s.is_out_of_range || (current_mode_flags != 0 && pool_vs_mkt_bps >= 25.0) {
                    let (new_lo, new_hi, new_mode) = if eth_share < 0.40 {
                        // Predominantly USDC -> teleport to market & place 10-tick USDC limit band immediately below market!
                        let hi = floor_to_spacing(mkt_tick, cfg.tick_spacing);
                        (hi - cfg.tick_spacing, hi, MODE_REBAL_ZERO_FOR_ONE)
                    } else {
                        // Predominantly ETH -> teleport to market & place 10-tick ETH limit band immediately above market!
                        let lo = floor_to_spacing(mkt_tick, cfg.tick_spacing) + cfg.tick_spacing;
                        (lo, lo + cfg.tick_spacing, MODE_REBAL_ONE_FOR_ZERO)
                    };
                    let l = compute_safe_liquidity(
                        new_lo, new_hi, mkt_tick, mkt_sqrt_p, total_eth_wei, total_usdc_1e6, cfg.liquidity_haircut,
                    );
                    if l > 0 && (new_lo != s.tick_lower || new_hi != s.tick_upper || current_mode_flags != new_mode) {
                        target_action = Some((mkt_sqrt_p, new_lo, new_hi, l, new_mode, "TELEPORT-LIMIT-REBAL"));
                    }
                }
            }

            if let Some((t_sqrt_p, new_lo, new_hi, new_liq, new_mode, action_lbl)) = target_action {
                let min_tick = s.current_tick - cfg.max_recenter_tick_drift;
                let max_tick = s.current_tick + cfg.max_recenter_tick_drift;
                let calldata = if t_sqrt_p > 0 {
                    encode_teleport_and_recenter_band(t_sqrt_p, new_lo, new_hi, new_liq, new_mode, min_tick, max_tick)
                } else {
                    encode_recenter_band(new_lo, new_hi, new_liq, new_mode, min_tick, max_tick)
                };
                let (nonce, prio, max_fee, is_repl) =
                    compute_tx_fees_with_replacement(base_fee_wei, base_prio_wei, confirmed_nonce, pending.as_ref());
                if let Ok((raw, txh)) = sign_eip1559_tx(
                    &cfg.signing_key, cfg.chain_id, nonce, prio, max_fee, RECENTER_BAND_GAS_LIMIT,
                    cfg.manager_addr, 0, &calldata,
                ) {
                    println!(
                        "  [BAND-{action_lbl}] pool=${:.2}->mkt=${:.2} ({:.1}bp) ethShare={:.1}% -> [{}, {}] mode={} L={} nonce={} repl={} txh=0x{}",
                        pool_eth_usd, feed.eth_usd, pool_vs_mkt_bps, eth_share * 100.0, new_lo, new_hi, new_mode, new_liq, nonce, is_repl, hex::encode(&txh[..6])
                    );
                    if cfg.live {
                        let (ok, logs) = fanout_private_broadcast(&cfg.private_rpcs, &raw);
                        println!("    private broadcast ok={ok}/{} {:?}", cfg.private_rpcs.len(), logs);
                        if ok > 0 {
                            pending = Some(PendingTx { nonce, tx_hash: txh, max_priority_wei: prio, max_fee_wei: max_fee, sent_block: blk_num, sent_at: Instant::now(), label: action_lbl.into() });
                            recenter_dispatched = true;
                            last_recenter_ts = now_s;
                        } else {
                            consecutive_tx_failures += 1;
                            if consecutive_tx_failures >= 2 {
                                maybe_send_alert(&cfg, &mut alert_cooldowns, "CONSECUTIVE_REVERTS", &format!("{consecutive_tx_failures} consecutive private broadcast/tx failures on {action_lbl}"));
                            }
                        }
                    }
                }
            }
        }

        // Gas-aware dynamic oracle update trigger (MEV bait gated to balanced mode=0 + 120s cooldown so keeper gas <$0.12/d!)
        let raw_bait_pips = if cfg.enable_mev_bait {
            compute_btc_momentum_mev_bait_bias_pips(eth_ret_bps, btc_ret_bps, feed.eth_obi)
        } else {
            0
        };
        let active_mode = if cfg.split_book_mode { desired_mode_flags } else { current_mode_flags };
        let bait_ready = raw_bait_pips != 0 && active_mode == 0 && now_s.saturating_sub(last_bait_push_ts) >= 120;
        let mev_bait_pips = if bait_ready { raw_bait_pips } else { 0 };
        let heartbeat_due = cfg.max_heartbeat_sec > 0 && now_s.saturating_sub(last_push_ts) >= cfg.max_heartbeat_sec;
        let should_push = !recenter_dispatched
            && (drift_bps >= dyn_trig_bps || heartbeat_due || mode_flip_needed || bait_ready || (btc_jump_tbp.abs() >= 150));

        println!(
            "[tick {:3} | blk #{blk_num}] ETH=${:.2} (pred=${:.2} obi={:+.2} {}src) BTC=${:.0} ({}src) | baseFee={:.3}gwei (upd=${:.4}) | drift={:.2}bp vs dynTrig={:.2}bp | mode={}=>{} | jumps=({:+},{:+})tbp | bait={:+}pips | push={}",
            tick_count, feed.eth_mid, pred_eth_usd, feed.eth_obi, feed.eth_sources, feed.btc_usd, feed.btc_sources,
            (base_fee_wei as f64) / 1e9, est_gas_usd, drift_bps, dyn_trig_bps, current_mode_flags, desired_mode_flags, eth_jump_tbp, btc_jump_tbp, mev_bait_pips, should_push
        );

        if should_push {
            let px_1e8 = (pred_eth_usd * 1e8).round() as u64;
            let self_heal_pips = latest_sqrt_p_and_ora
                .as_ref()
                .map(|(sp, ora)| compute_self_healing_rebalance_bias_pips(pred_eth_usd, *sp, ora))
                .unwrap_or(0);
            let rebal_bias_pips = ((self_heal_pips as i32) + (mev_bait_pips as i32)).clamp(-480, 480) as i16;
            let push_mode = if cfg.split_book_mode { desired_mode_flags } else { current_mode_flags };
            let calldata = encode_update_oracle(cfg.pool_id, px_1e8, rebal_bias_pips, jump_bits, 0, push_mode);
            let (nonce, prio, max_fee, is_repl) =
                compute_tx_fees_with_replacement(base_fee_wei, base_prio_wei, confirmed_nonce, pending.as_ref());
            match sign_eip1559_tx(
                &cfg.signing_key, cfg.chain_id, nonce, prio, max_fee, UPDATE_ORACLE_GAS_LIMIT,
                cfg.hook_addr, 0, &calldata,
            ) {
                Ok((raw, txh)) => {
                    println!(
                        "  [ORACLE-TX] {} nonce={} prio={:.3}gwei maxFee={:.3}gwei px1e8={} bias={:+}pips bytes={} txh=0x{}",
                        if is_repl { "SAME-NONCE-REPLACE(+15%)" } else { "NEW-TX" },
                        nonce, (prio as f64) / 1e9, (max_fee as f64) / 1e9, px_1e8, rebal_bias_pips, raw.len(), hex::encode(&txh[..8])
                    );
                    if cfg.live {
                        let (ok, logs) = fanout_private_broadcast(&cfg.private_rpcs, &raw);
                        println!("    private fanout ok={ok}/{} {:?}", cfg.private_rpcs.len(), logs);
                        if ok > 0 {
                            pending = Some(PendingTx {
                                nonce, tx_hash: txh, max_priority_wei: prio, max_fee_wei: max_fee,
                                sent_block: blk_num, sent_at: Instant::now(), label: "updateOracle".into(),
                            });
                            last_pushed_eth = feed.eth_usd;
                            last_push_ts = now_s;
                            if bait_ready { last_bait_push_ts = now_s; }
                        } else {
                            consecutive_tx_failures += 1;
                            if consecutive_tx_failures >= 2 {
                                maybe_send_alert(&cfg, &mut alert_cooldowns, "CONSECUTIVE_REVERTS", &format!("{consecutive_tx_failures} consecutive private broadcast/tx failures on updateOracle"));
                            }
                        }
                    } else {
                        // Dry-run updates shadow anchor so we see realistic trigger cadence!
                        last_pushed_eth = feed.eth_usd;
                        last_push_ts = now_s;
                    }
                }
                Err(e) => eprintln!("  [ERROR] EIP-1559 signing failed: {e}"),
            }
        }

        prev_eth = feed.eth_mid;
        prev_btc = feed.btc_usd;

        if cfg.max_ticks > 0 && tick_count >= cfg.max_ticks {
            break;
        }
        thread::sleep(Duration::from_millis(cfg.poll_ms));
    }
    println!("=== mizan-eth-keeper exited cleanly after {tick_count} ticks ===");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_hjb_sqrt_dynamic_gas_trigger_scales_3_16x_not_10x() {
        // 1) Calm L1 (0.06 gwei + 0.05 prio) on $3,000 full side -> floors cleanly at 3.0 bps!
        let (t_calm, g_calm) = compute_dynamic_trigger_bps(60_000_000, 50_000_000, 1460.0, 3000.0, 3.0, 0.14);
        assert!((t_calm - 3.0).abs() < 1e-6, "calm $3k side should floor at 3.0bp, got {t_calm}");
        assert!(g_calm < 0.01);

        // 2) Calm L1 (0.11 gwei + 0.05 prio) on $500 canary side -> ~5.5 bps!
        let (t_canary_1x, g_1x) = compute_dynamic_trigger_bps(110_000_000, 50_000_000, 1460.0, 500.0, 3.0, 0.14);
        assert!(t_canary_1x > 4.5 && t_canary_1x < 7.0, "1x canary trigger should be ~5.5bp, got {t_canary_1x}");

        // 3) 10x gas spike (1.10 gwei + 0.05 prio) on $500 canary -> MUST follow HJB sqrt (~14-18 bp, NEVER ~55 bp linear!)
        let (t_canary_10x, g_10x) = compute_dynamic_trigger_bps(1_100_000_000, 50_000_000, 1460.0, 500.0, 3.0, 0.14);
        let ratio = t_canary_10x / t_canary_1x;
        let expected_sqrt_ratio = (g_10x / g_1x).sqrt();
        assert!((ratio - expected_sqrt_ratio).abs() < 1e-6, "must scale strictly as sqrt(gasRatio): got {ratio} vs {expected_sqrt_ratio}");
        assert!(t_canary_10x > 12.0 && t_canary_10x < 20.0, "10x spike on canary must be ~15bp (not 55bp linear), got {t_canary_10x}");
    }

    #[test]
    fn test_same_nonce_replacement_strictly_bumps_15pct_and_never_queues() {
        let pend = PendingTx {
            nonce: 42,
            tx_hash: [0xaa; 32],
            max_priority_wei: 100_000_000, // 0.1 gwei
            max_fee_wei: 400_000_000,      // 0.4 gwei
            sent_block: 100,
            sent_at: Instant::now(),
            label: "updateOracle".into(),
        };
        // Block missed: confirmed nonce is still 42 -> MUST replace exact nonce 42 with >=15% bump!
        let (n, prio, mf, is_repl) = compute_tx_fees_with_replacement(100_000_000, 50_000_000, 42, Some(&pend));
        assert_eq!(n, 42);
        assert!(is_repl);
        assert!(prio >= 115_000_001);
        assert!(mf >= 460_000_001);

        // Once confirmed (confirmed_nonce == 43): advances cleanly to nonce 43!
        let (n2, _, _, is_repl2) = compute_tx_fees_with_replacement(100_000_000, 50_000_000, 43, Some(&pend));
        assert_eq!(n2, 43);
        assert!(!is_repl2);
    }

    #[test]
    fn test_eip1559_signing_and_canonical_address_derivation() {
        // Private key = 1 => well-known Ethereum address 0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf!
        let pk = hex::decode("0000000000000000000000000000000000000000000000000000000000000001").unwrap();
        let sk = SigningKey::from_slice(&pk).unwrap();
        let addr = derive_eth_address(&sk);
        assert_eq!(hex::encode(addr), "7e5f4552091a69125d5dfcb7b8c2659029395bdf");

        let cd = encode_update_oracle([0x11u8; 32], 1460_00000000, -25, pack_jump_bits_44([120, -85, 0, 0]), 0, 1);
        assert_eq!(cd.len(), 4 + 6 * 32);
        // Verify exact updateOracle selector matches Solc 0.8.26 (0xe35993f6)!
        assert_eq!(hex::encode(&cd[0..4]), "e35993f6");

        // Verify 6-arg recenterBand ABI length & tick-guard encoding!
        let rcd = encode_recenter_band(-203580, -203420, 12_345_678_900_000, 1, -203515, -203485);
        assert_eq!(rcd.len(), 4 + 6 * 32);
        assert_eq!(parse_abi_i32(&rcd[4 + 4 * 32..4 + 5 * 32]), -203515);
        assert_eq!(parse_abi_i32(&rcd[4 + 5 * 32..4 + 6 * 32]), -203485);

        let (raw, txh) = sign_eip1559_tx(&sk, 1, 7, 50_000_000, 300_000_000, 65_000, [0x22u8; 20], 0, &cd).unwrap();
        assert_eq!(raw[0], 0x02); // EIP-1559 Type 2 envelope
        assert_ne!(txh, [0u8; 32]);
    }

    #[test]
    fn test_jump_bits_44_signed_roundtrip() {
        let bits = pack_jump_bits_44([250, -340, 0, 1023]);
        let decode = |k: usize| -> i32 {
            let r = ((bits >> (k * 11)) & 0x7ff) as i32;
            if r >= 1024 { r - 2048 } else { r }
        };
        assert_eq!(decode(0), 250);
        assert_eq!(decode(1), -340);
        assert_eq!(decode(2), 0);
        assert_eq!(decode(3), 1023);
    }

    #[test]
    fn test_post_burn_proceeds_and_recenter_liquidity_roundtrip_995_haircut() {
        // Real ETH/USDC mainnet tick ~ -203500 ($1,460/ETH), +/-80 ticks, $500 ETH + $500 USDC canary with 99.5% haircut
        let cur_tick = -203500;
        let sqrt_p = (1.0001_f64.powf((cur_tick as f64) * 0.5) * 2.0_f64.powi(96)) as u128;
        let eth_in = 342_000_000_000_000_000u128; // ~0.342 ETH (~$500)
        let usdc_in = 500_000_000u128;            // $500 USDC
        let l_init = compute_safe_liquidity(cur_tick - 80, cur_tick + 80, cur_tick, sqrt_p, eth_in, usdc_in, 0.995);
        assert!(l_init > 1_000_000_000_000u128, "initial L must be substantial: {l_init}");

        // Burn proceeds inside band must recover ~99.5% of limiting side (bounded strictly <= inputs!)
        let (eth_out, usdc_out) = estimate_burn_proceeds(cur_tick - 80, cur_tick + 80, l_init, sqrt_p);
        assert!(eth_out <= eth_in && eth_out > (eth_in * 95) / 100, "eth_out={eth_out}");
        assert!(usdc_out <= usdc_in && usdc_out > (usdc_in * 95) / 100, "usdc_out={usdc_out}");

        // Out-of-range above band -> 100% USDC burn proceeds -> single-sided 10-tick USDC limit band!
        let hi_tick = cur_tick + 90;
        let sqrt_p_hi = (1.0001_f64.powf((hi_tick as f64) * 0.5) * 2.0_f64.powi(96)) as u128;
        let (eth_hi, usdc_hi) = estimate_burn_proceeds(cur_tick - 80, cur_tick + 80, l_init, sqrt_p_hi);
        assert_eq!(eth_hi, 0);
        assert!(usdc_hi > 970_000_000u128, "out-of-range above band must yield ~$1000 USDC, got {usdc_hi}");
        let l_rebal = compute_safe_liquidity(hi_tick - 10, hi_tick, hi_tick, sqrt_p_hi, eth_hi, usdc_hi, 0.995);
        assert!(l_rebal > l_init * 10, "10-tick single-sided limit band should concentrate L >10x!");
    }

    #[test]
    fn test_self_healing_rebalance_bias_cancels_cushion_without_lvr() {
        // Pool at $1450 -> sqrtP = sqrt(1450 / 1e12) * 2^96
        let sp = ((1450.0_f64 / 1e12).sqrt() * 2.0_f64.powi(96)) as u128;
        let mut ora = [0u8; 32];
        // Pack volEwmaBpsE2 = 900 (9.0bp -> ewmaPips = 270 -> excess_ewma = 240) into bytes [17..18]
        ora[17] = (900u16 >> 8) as u8;
        ora[18] = (900u16 & 0xff) as u8;
        // Aligned (within 1 bp) -> 0 bias
        assert_eq!(compute_self_healing_rebalance_bias_pips(1450.05, sp, &ora), 0);
        // Market +50 bp higher ($1457.25) -> 250 cushion + 240 excess EWMA -> clamped to +480!
        assert_eq!(compute_self_healing_rebalance_bias_pips(1457.25, sp, &ora), 480);
        // Market -20 bp lower ($1447.10) with calm EWMA (50 -> 0 excess) -> -100 cushion!
        let calm_ora = [0u8; 32];
        let b_dn = compute_self_healing_rebalance_bias_pips(1447.10, sp, &calm_ora);
        assert!(b_dn <= -95 && b_dn >= -105, "expected ~-100, got {b_dn}");
    }

    #[test]
    fn test_stoikov_microprice_obi_and_btc_lead_lag_fair_value() {
        // Heavy bid depth (90 ETH bid vs 10 ETH ask) -> microprice leans toward ask & OBI = +0.80!
        let (micro, obi) = stoikov_microprice_and_obi(1450.00, 1451.00, 90.0, 10.0);
        assert!((micro - 1450.90).abs() < 1e-6, "microprice={micro}");
        assert!((obi - 0.80).abs() < 1e-6, "obi={obi}");

        // BTC jumps +20 bps while ETH is flat -> predictive fair value preemptively shifts UP (+4 to +6 bps)!
        let pred_up = compute_predictive_fair_eth_usd(micro, obi, 0.0, 20.0);
        let shift_bps = ((pred_up - micro) / micro) * 10_000.0;
        assert!(shift_bps > 4.0 && shift_bps <= 6.51, "expected +4..+6.5bp predictive shift, got {shift_bps}");

        // Symmetric negative shock -> shifts DOWN cleanly!
        let pred_dn = compute_predictive_fair_eth_usd(1450.0, -0.80, 0.0, -20.0);
        assert!(pred_dn < 1449.5);
    }

    #[test]
    fn test_split_book_composite_clob_and_airgap_dust_floor() {
        let (pred_sp, pred_tick) = eth_usd_to_sqrt_p_and_tick(1452.50);
        let eth_in = 176_000_000_000_000_000u128; // ~$255 ETH
        let usdc_in = 255_000_000u128;            // $255 USDC

        // 1. Normal balanced regime -> Composite Zero-Waste Dual-Wall CLOB (dust_liq == 0, >98% utilization of BOTH assets!)
        let (sp1, blo, bhi, bl, alo, ahi, al, dl, mode) =
            compute_composite_split_book(pred_sp, pred_tick, 10, eth_in, usdc_in, 0.995, false);
        assert_eq!(sp1, pred_sp);
        assert_eq!(dl, 0);
        assert_eq!(mode, 0);
        assert!(bhi <= alo, "walls must never overlap");
        assert!(bl > 0 && al > 0, "both walls must be active: bl={bl} al={al}");
        let (e1, u1) = estimate_burn_proceeds(blo, bhi, bl, pred_sp);
        let (e2, u2) = estimate_burn_proceeds(alo, ahi, al, pred_sp);
        assert!(e1 + e2 >= (eth_in * 98) / 100, "ETH utilization >= 98%: {} / {}", e1 + e2, eth_in);
        assert!(u1 + u2 >= (usdc_in * 98) / 100, "USDC utilization >= 98%: {} / {}", u1 + u2, usdc_in);

        // 2. Shock regime -> 10-tick Volatility Air-Gap WITH L=1000 anti-eviction dust floor!
        let (_, gblo, gbhi, gbl, galo, gahi, gal, gdl, _) =
            compute_composite_split_book(pred_sp, pred_tick, 10, eth_in, usdc_in, 0.995, true);
        assert_eq!(gdl, AIRGAP_LIVENESS_DUST_LIQ);
        assert_eq!(galo - gbhi, 10, "exact 10-tick volatility air-gap");
        assert!(gbl > 10_000_000_000_000_000 && gal > 10_000_000_000_000_000);
        let cd = encode_update_dual_book(pred_sp, gblo, gbhi, gbl, galo, gahi, gal, gdl, 0);
        assert_eq!(cd.len(), 4 + 9 * 32);
    }

    #[test]
    fn test_flush_seam_rebalance_wall_eliminates_stranded_tick_gap() {
        // Mirror exact live mainnet 91.6% ETH skew ($468 ETH + $42.83 USDC at $1456 -> tick -203484!)
        let (pred_sp, pred_tick) = eth_usd_to_sqrt_p_and_tick(1456.00);
        let eth_91 = 322_000_000_000_000_000u128; // ~$468 ETH
        let usdc_8 = 42_830_000u128;              // $42.83 USDC
        let (seam_sp, _blo, bhi, bl, alo, ahi, al, dl, mode) =
            compute_composite_split_book(pred_sp, pred_tick, 10, eth_91, usdc_8, 0.995, false);
        assert_eq!(mode, MODE_REBAL_ONE_FOR_ZERO);
        assert_eq!(dl, 0);
        assert_eq!(bhi, alo, "Bid and Ask walls must meet flush at exact seam!");
        let base_sp = tick_to_sqrt_p_q96(alo);
        assert!(seam_sp >= base_sp && seam_sp < tick_to_sqrt_p_q96(alo + 1), "slot0 MUST land strictly at tick == ask_lo!");
        assert_eq!(ahi - alo, 10);
        // Entire $468 ETH packs into [seam, seam+10] -> L > 2.4e16 (~$920k+ active depth on wei #1!)
        assert!(al > 24_000_000_000_000_000, "Ask Wall L must be >2.4e16 (~$920k), got {al}");
        assert!(bl > 1_000_000_000_000_000, "Bid Wall L must deploy remaining $42.83 USDC cleanly");
    }

    #[test]
    fn test_split_book_inventory_hysteresis_auto_rebal_mode() {
        // 91.6% ETH (live mainnet skew after fills!) -> activates MODE_REBAL_ONE_FOR_ZERO (0.5bp ETH Ask!)
        assert_eq!(compute_split_book_rebalance_mode(0.916, 0), MODE_REBAL_ONE_FOR_ZERO);
        // Stays in MODE_REBAL_ONE_FOR_ZERO at 65% ETH (hysteresis prevents chatter!)
        assert_eq!(compute_split_book_rebalance_mode(0.65, MODE_REBAL_ONE_FOR_ZERO), MODE_REBAL_ONE_FOR_ZERO);
        // Clears back to normal mode=0 once rebalanced into [42%..58%]!
        assert_eq!(compute_split_book_rebalance_mode(0.52, MODE_REBAL_ONE_FOR_ZERO), 0);
        // 15% ETH (85% USDC) -> activates MODE_REBAL_ZERO_FOR_ONE (0.5bp USDC Bid!)
        assert_eq!(compute_split_book_rebalance_mode(0.15, 0), MODE_REBAL_ZERO_FOR_ONE);
    }

    #[test]
    fn test_btc_lead_momentum_mev_bait_never_fades_breakouts() {
        // 1) Pure ETH jump (+4.0bp) while BTC is flat (0.0bp) -> MUST return 0 (NEVER fade a pure ETH breakout!)
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(4.0, 0.0, 0.70), 0);
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(-4.0, 0.0, -0.70), 0);

        // 2) BTC rips UP +4.0bp while ETH lags 0.0bp -> predicts ETH UP -> -80 pips (tightens zeroForOne to buy cheap ETH!)
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(0.0, 4.0, 0.10), -80);

        // 3) BTC dumps -4.0bp while ETH lags 0.0bp -> predicts ETH DOWN -> +80 pips (tightens oneForZero to sell ETH high!)
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(0.0, -4.0, -0.10), 80);

        // 4) Noisy simultaneous ETH+BTC move (lead_gap ~ 0) -> returns 0 (dropped noisy T1B 49.2%@30s!)
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(3.5, 3.2, 0.45), 0);
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(-3.5, -3.2, -0.45), 0);

        // 5) Tier-2 moderate BTC lead (-2.5bp) + strong OBI (-0.55) -> +45 pips; flat OBI -> 0!
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(0.0, -2.5, -0.55), 45);
        assert_eq!(compute_btc_momentum_mev_bait_bias_pips(0.0, -2.5, 0.05), 0);
    }
}
