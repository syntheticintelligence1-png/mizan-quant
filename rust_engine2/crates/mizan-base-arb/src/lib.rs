//! Engine #3 Rust (`mizan-base-arb`) for Base Mainnet (`chainId = 8453`).
//!
//! Modules:
//! - `halal`: Gate-5 pure-spot Base token whitelist & cycle validation (`is_halal_token`, `is_halal_lp_token`, `is_halal_cycle`).
//! - `swap_math`: Exact integer Q64.96 Uniswap v3/v4 `SwapMath`, lifted hook fees, cyclic solver, and `mizan_engine2_bnb` bridge.
//! - `feed`: 200ms Base feed (`eth_subscribe("newHeads")` WebSocket + `Multicall3` + HTTP fallback + deterministic sim fallback).
//! - `sequencer`: Shadow-mode multi-venue cycle evaluator & EIP-1559 Base sequencer transaction builder (`chainId = 8453`).

pub mod feed;
pub mod halal;
pub mod sequencer;
pub mod swap_math;
